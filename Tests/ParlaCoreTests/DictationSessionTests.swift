import XCTest
@testable import ParlaCore

/// The dictation flow, driven exactly like HotkeyTests drives HotkeyMonitor:
/// feed events, assert on the returned effect list. Nothing here touches AX, a
/// mic, whisper or the network — that is the whole point of the extraction.
final class DictationSessionTests: XCTestCase {
    typealias Event = DictationSession.Event
    typealias Effect = DictationSession.Effect
    typealias Session = DictationSession.Session
    typealias Landed = DictationSession.Landed

    let m = DictationSession()   // fresh per test method (XCTest builds a new instance)

    func settings(history: Bool = true, dictionary: [String] = []) -> Settings {
        var s = Settings()
        s.historyEnabled = history
        s.dictionary = dictionary
        return s
    }

    /// Effects of the last event in the sequence.
    @discardableResult
    func run(_ events: Event...) -> [Effect] {
        var last: [Effect] = []
        for e in events { last = m.handle(e) }
        return last
    }

    /// Every effect the sequence produced, in order.
    @discardableResult
    func runAll(_ events: Event...) -> [Effect] {
        events.flatMap { m.handle($0) }
    }

    /// Logs are free-form prose; assert on them only where the content is the point.
    func quiet(_ fx: [Effect]) -> [Effect] {
        fx.filter {
            // These tests assert the existing delivery flow. The production host
            // tests separately assert final-result text, eligibility and once-only order.
            switch $0 { case .log, .finalResult: return false; default: return true }
        }
    }

    /// The session the machine currently has in the foreground.
    var session: Session {
        switch m.state {
        case .starting(let s), .recording(let s), .transcribing(let s): return s
        case .idle, .polishing:
            XCTFail("no foreground session: \(m.state)")
            return Session(gen: -1, mode: .dictation, settings: Settings(), cleanupConfigured: false)
        }
    }

    /// fn-down → mic live → focus sampled. Leaves the machine recording.
    @discardableResult
    func startDictation(_ s: Settings? = nil, cleanup: Bool = true, live: Bool = false,
                        focus: Inserter.FocusTarget = .editable) -> Session {
        let set = s ?? settings()
        _ = m.handle(.startDictation(settings: set, cleanupConfigured: cleanup, live: live))
        _ = m.handle(.recorderStarted(gen: m.gen))
        _ = m.handle(.focusSampled(gen: m.gen, focus: focus))
        return session
    }

    func probe(_ focus: Inserter.FocusTarget = .editable, bundleID: String? = "com.apple.TextEdit",
               appName: String? = "TextEdit", typedIsOurs: Bool = false) -> LandingProbe {
        LandingProbe(focus: focus, bundleID: bundleID, appName: appName, typedIsOurs: typedIsOurs)
    }

    /// Ordinary insertion now carries raw provenance for default-on receipts.
    func original(_ session: Session, _ raw: String) -> OriginalDictationContext? {
        OriginalDictationContext(raw: raw, generation: session.gen,
                                 operationID: session.operation.id, maximumBytes: .max)
    }

    // MARK: - Happy path

    func pending(_ s: Session, focus: Inserter.FocusTarget = .unknown, singleLine: Bool = false,
                 raw: String = "hi Sam thanks best Alex") -> Landed {
        let probe = LandingProbe(focus: focus, bundleID: "com.google.Chrome", appName: "Chrome",
                                 deferInsertionUntilClean: true,
                                 browserURL: "https://mail.google.com/mail/u/0/", singleLine: singleLine)
        let fx = m.handle(.transcribed(s, raw: raw, probe: probe))
        XCTAssertFalse(fx.contains { if case .insertText = $0 { return true }; return false })
        guard case .polish(_, let landed)? = fx.first(where: {
            if case .polish = $0 { return true }; return false
        }) else { XCTFail("no cleanup request"); fatalError() }
        XCTAssertEqual(landed.landing, .pending)
        XCTAssertEqual(landed.browserURL, probe.browserURL)
        return landed
    }

    func testOpaqueEmailFieldReceivesCleanedTextOnceWithoutAXReplacement() {
        let s = startDictation()
        let landed = pending(s)
        let email = "Hi Sam,\n\nThanks.\n\nBest,\nAlex"
        let fx = m.handle(.cleanReady(s, landed, text: email, failure: nil, focus: .unknown))
        XCTAssertEqual(fx.filter { if case .insertText = $0 { return true }; return false }, [.insertText(email, original: original(s, landed.raw))])
        XCTAssertFalse(fx.contains { if case .replaceTailIfOurs = $0 { return true }; return false })
        XCTAssertTrue(fx.contains(.hud(.done)))
        XCTAssertTrue(fx.contains(.appendHistory(raw: landed.raw, cleaned: email, appName: "Chrome")))
        XCTAssertEqual(m.state, .idle)
    }

    func testDeferredCleanupFailureStillDeliversRawWithReason() {
        let s = startDictation()
        let landed = pending(s)
        let fx = m.handle(.cleanReady(s, landed, text: landed.raw, failure: "cleanup timed out", focus: .editable))
        XCTAssertTrue(fx.contains(.insertText(landed.raw, original: original(s, landed.raw))))
        XCTAssertTrue(fx.contains(.hud(.rawFallback("cleanup timed out"))))
    }

    func testChangedNumberKeepsTranscriptOnceAndRecordsFailedCleanup() {
        let s = startDictation()
        let landed = pending(s, raw: "send 15")
        let fx = m.handle(.cleanReady(s, landed, text: "Send 50.", failure: nil, focus: .editable))
        XCTAssertEqual(fx.filter { if case .insertText = $0 { return true }; return false },
                       [.insertText(landed.raw, original: original(s, landed.raw))])
        XCTAssertEqual(fx.filter { if case .hud = $0 { return true }; return false },
                       [.hud(.rawFallback("cleanup changed a number"))])
        XCTAssertTrue(fx.contains(.appendHistory(raw: landed.raw, cleaned: nil, appName: "Chrome")))
        XCTAssertTrue(fx.contains(.finalResult(s, .text(landed.raw, .localFallback))))
    }

    func testMeaningRejectionsLeaveTheProviderFailureStreakAlone() throws {
        var streak: (reason: String, count: Int)?
        let timeout = HUDState.rawFallback("cleanup timed out")
        timeout.updateCleanupFailures(&streak)
        timeout.updateCleanupFailures(&streak)
        for (raw, cleaned) in [("15", "50"), ("don't push", "push")] {
            let s = startDictation()
            let landed = pending(s, raw: raw)
            let fx = m.handle(.cleanReady(s, landed, text: cleaned, failure: nil, focus: .editable))
            let hud = try XCTUnwrap(fx.compactMap { if case .hud(let state) = $0 { return state }; return nil }.first)
            hud.updateCleanupFailures(&streak)
            XCTAssertEqual(streak?.reason, "cleanup timed out")
            XCTAssertEqual(streak?.count, 2)
        }
        timeout.updateCleanupFailures(&streak)
        XCTAssertEqual(streak?.count, 3)
        HUDState.done.updateCleanupFailures(&streak)
        XCTAssertNil(streak)
    }

    func testLostNegationDoesNotReplaceAlreadyTypedText() throws {
        let s = startDictation()
        let fx = m.handle(.transcribed(s, raw: "don't push", probe: probe()))
        let landed = try XCTUnwrap(fx.compactMap { if case .polish(_, let l) = $0 { return l }; return nil }.first)
        XCTAssertEqual(landed.landing, .field)
        let swap = m.handle(.cleanReady(s, landed, text: "Push.", failure: nil, focus: .editable))
        XCTAssertFalse(swap.contains { if case .replaceTailIfOurs = $0 { return true }; return false })
        XCTAssertTrue(swap.contains(.hud(.rawFallback("cleanup changed a negation"))))
        XCTAssertTrue(swap.contains(.appendHistory(raw: landed.raw, cleaned: nil, appName: "TextEdit")))
    }

    func testSpokenCorrectionStillDeliversCleanup() {
        let s = startDictation()
        let landed = pending(s, raw: "send five no wait ten")
        let fx = m.handle(.cleanReady(s, landed, text: "Send 10.", failure: nil, focus: .editable))
        XCTAssertTrue(fx.contains(.insertText("Send 10.", original: original(s, landed.raw))))
        XCTAssertTrue(fx.contains(.hud(.done)))
        XCTAssertTrue(fx.contains(.appendHistory(raw: landed.raw, cleaned: "Send 10.", appName: "Chrome")))
    }

    func testNonEnglishCleanupSkipsEnglishWordsButStillChecksDigits() {
        var config = settings()
        config.language = "de"
        let s = startDictation(config)
        let landed = pending(s, raw: "das ist nicht der Fall 15")
        let fx = m.handle(.cleanReady(s, landed, text: "Das ist nicht der Fall 50.", failure: nil, focus: .editable))
        XCTAssertTrue(fx.contains(.insertText(landed.raw, original: original(s, landed.raw))))
        XCTAssertTrue(fx.contains(.hud(.rawFallback("cleanup changed a number"))))

        let next = startDictation(config)
        let quote = pending(next, raw: "das heißt don't push")
        let translated = m.handle(.cleanReady(next, quote, text: "Das heißt nicht drücken.", failure: nil, focus: .editable))
        XCTAssertTrue(translated.contains(.insertText("Das heißt nicht drücken.", original: original(next, quote.raw))))
        XCTAssertTrue(translated.contains(.hud(.done)))
    }

    func testMeaningFallbackPreservesLocalRulesAndHistory() {
        var config = settings()
        config.replacements = [.init(source: "team", replacement: "Team 7")]
        let s = startDictation(config)
        let landed = pending(s, raw: "call team")
        let fx = m.handle(.cleanReady(s, landed, text: "Don't call Team 7.", failure: nil, focus: .editable))
        XCTAssertTrue(fx.contains(.insertText("call Team 7", original: original(s, landed.raw))))
        XCTAssertTrue(fx.contains(.hud(.rawFallback("cleanup changed a negation"))))
        XCTAssertTrue(fx.contains(.appendHistory(raw: landed.raw, cleaned: "call Team 7", appName: "Chrome")))
    }

    func testLockedSnippetCanAddNumbersAndNegation() {
        var config = settings()
        config.snippets = ["warning": "Don't enter after 5."]
        let s = startDictation(config)
        let landed = pending(s, raw: "warning")
        let fx = m.handle(.cleanReady(s, landed, text: "Don't enter after 5.", failure: nil, focus: .editable))
        XCTAssertTrue(fx.contains(.insertText("Don't enter after 5.", original: original(s, landed.raw))))
        XCTAssertTrue(fx.contains(.hud(.done)))
    }

    func testDictatedPresetCanChangeNumbersAndNegation() {
        var config = settings()
        let preset = TransformPreset(name: "Rewrite", instruction: "Give a counterexample")
        config.outputMode = .selectedPreset
        config.transformPresets = [preset]
        config.selectedPresetID = preset.id
        let s = startDictation(config)
        let landed = pending(s, raw: "send five")
        let fx = m.handle(.cleanReady(s, landed, text: "Don't send 10.", failure: nil, focus: .editable))
        XCTAssertTrue(fx.contains(.insertText("Don't send 10.", historyEnabled: true)))
        XCTAssertTrue(fx.contains(.hud(.done)))
    }

    func testDeferredTargetChangeParksInHistoryWithoutTyping() {
        let s = startDictation()
        let landed = pending(s)
        let fx = m.handle(.cleanReady(s, landed, text: "Hi Sam.", failure: nil, focus: .none))
        XCTAssertFalse(fx.contains { if case .insertText = $0 { return true }; return false })
        XCTAssertTrue(fx.contains(.offerCopy("Hi Sam.", generation: s.gen)))
        XCTAssertTrue(fx.contains(.appendHistory(raw: landed.raw, cleaned: "Hi Sam.", appName: "Chrome")))
    }

    func testDeferredTerminalPasteSurvivesOutputAndOpaqueFocus() {
        let s = startDictation(focus: .unknown)
        let probe = LandingProbe(focus: .unknown, bundleID: "com.mitchellh.ghostty",
                                 appName: "Ghostty", deferInsertionUntilClean: true)
        let fx = m.handle(.transcribed(s, raw: "review this code", probe: probe))
        guard case .polish(_, let landed)? = fx.first(where: {
            if case .polish = $0 { return true }; return false
        }) else { return XCTFail("no cleanup request") }
        let before = InsertionDestination(process: 42, window: "terminal-window",
                                          windowNumber: 7, element: "terminal-screen")
        // The terminal has emitted output and temporarily stopped exposing AX
        // focus while cleanup was pending, but its window is still the target.
        let after = InsertionDestination<String>(process: 42, window: nil,
                                                  windowNumber: 7, element: nil)
        let currentFocus = Inserter.pasteFocus(.none, trusted: true, hasFrontmostApplication: true)
        let result = m.handle(.cleanReady(s, landed, text: "Review this code.", failure: nil,
                                         focus: before.matches(after) ? currentFocus : .none))
        XCTAssertEqual(result.filter { if case .insertText = $0 { return true }; return false },
                       [.insertText("Review this code.", original: original(s, "review this code"))])
        XCTAssertTrue(result.contains(.hud(.done)))
        XCTAssertFalse(result.contains(.hud(.savedToHistory)))
    }

    func testDeferredSecureTargetDropsTextAndHistory() {
        let s = startDictation()
        let landed = pending(s)
        let fx = m.handle(.cleanReady(s, landed, text: "secret", failure: nil, focus: .secure))
        XCTAssertFalse(fx.contains { if case .insertText = $0 { return true }; return false })
        XCTAssertFalse(fx.contains { if case .appendHistory = $0 { return true }; return false })
        XCTAssertFalse(fx.contains { if case .offerCopy = $0 { return true }; return false })
        XCTAssertTrue(fx.contains(.secureRefusal("Not supported in password fields")))
    }

    func testDeferredStaleGenerationDoesNotTypeOrChangeNewHUD() {
        let s = startDictation()
        let landed = pending(s)
        _ = startDictation()
        let fx = m.handle(.cleanReady(s, landed, text: "Hi Sam.", failure: nil, focus: .editable))
        XCTAssertFalse(fx.contains { if case .insertText = $0 { return true }; return false })
        XCTAssertFalse(fx.contains { if case .hud = $0 { return true }; return false })
        XCTAssertTrue(fx.contains(.appendHistory(raw: landed.raw, cleaned: "Hi Sam.", appName: "Chrome")))
    }

    func testDeferredSingleLineFieldFlattensModelParagraphs() {
        let s = startDictation()
        let landed = pending(s, singleLine: true)
        let fx = m.handle(.cleanReady(s, landed, text: "Project\n\nupdate", failure: nil, focus: .editable))
        XCTAssertTrue(fx.contains(.insertText("Project update", original: original(s, landed.raw))))
    }

    /// The cleaned swap flattens by the same rule as the raw landing: browser chat
    /// sites and single-line fields, not just native chat apps.
    func testCleanedSwapIntoBrowserChatTypesNoNewline() {
        let s = startDictation()
        _ = m.handle(.stopRequested)
        let probe = LandingProbe(focus: .editable, bundleID: "com.google.Chrome", appName: "Chrome",
                                 browserURL: "https://app.slack.com/client/T1/C1")
        let fx = m.handle(.transcribed(s, raw: "hi there", probe: probe))
        guard case .polish(_, let landed)? = fx.first(where: {
            if case .polish = $0 { return true }; return false
        }) else { return XCTFail("no cleanup request") }
        let swap = m.handle(.cleanReady(s, landed, text: "Hi.\n\nThere.", failure: nil, focus: .editable))
        guard case let .replaceTailIfOurs(_, _, append, _, _)? = swap.first(where: {
            if case .replaceTailIfOurs = $0 { return true }; return false
        }) else { return XCTFail("no swap") }
        XCTAssertFalse(append.contains("\n"))
    }

    func testHappyPathNoCleanupLandsRawAndStops() {
        let s = startDictation(cleanup: false)
        XCTAssertEqual(quiet(m.handle(.stopRequested)),
                       [.trace(.fnUp), .stopCapture(discard: false), .menuBar(.busy),
                        .hud(.transcribing), .transcribeFinal(s, typedLedger: "")])
        XCTAssertEqual(m.state, .transcribing(s))

        let fx = m.handle(.transcribed(s, raw: "hello world", probe: probe()))
        XCTAssertEqual(quiet(fx), [
            .insertText("hello world", original: original(s, "hello world")),
            .hud(.done),                 // no polish coming ⇒ terminal state, no interstitial
            .trace(.landed),
            .playSound(.finish),
            .appendHistory(raw: "hello world", cleaned: nil, appName: "TextEdit"),
            .flushTrace, .menuBar(.idle), .releaseModelIfPolicyImmediate,
        ])
        XCTAssertEqual(m.state, .idle)
        XCTAssertFalse(m.isCapturing)
    }

    func testStartDictationEffectsAndStates() {
        // The warm HEAD request goes out BEFORE the capture start: it exists to
        // finish the TLS handshake before the polish POST, and everything in
        // .applyPreferencesAndStartCapture (recorder.start, the AX focus probe
        // behind it, a possible model reload) is latency it would queue behind.
        XCTAssertEqual(m.handle(.startDictation(settings: settings(), cleanupConfigured: true, live: false)),
                       [.captureAccepted(session), .trace(.fnDown), .warmCleanupEndpoint,
                        .applyPreferencesAndStartCapture(settings())])
        XCTAssertTrue(m.isCapturing)
        // The focus probe is an effect the machine emits after the cue, not
        // something the interpreter decides by looking at `state`.
        XCTAssertEqual(m.handle(.recorderStarted(gen: 1)),
                       [.menuBar(.recording), .hud(.listening(command: false)), .playSound(.start),
                        .sampleFocus(gen: 1)])
        XCTAssertEqual(m.handle(.focusSampled(gen: 1, focus: .editable)),
                       [.captureAcknowledged(session), .ensureModelLoaded, .startStreamLoop(gen: 1, dictionary: [], preview: false)])
        XCTAssertTrue(m.isCapturing)
    }

    // MARK: - Effect order under nested events

    /// The property itself: an effect that dispatches another event APPENDS that
    /// event's effects behind the ones still pending, instead of splicing a whole
    /// nested list into the middle of the list currently running.
    ///
    /// Today's fn-down list survives a recursive interpreter only by accident —
    /// the one effect that dispatches (`.applyPreferencesAndStartCapture`) is
    /// last. Put anything after it, as `.warmCleanupEndpoint` once was, and
    /// recursion silently runs it after the whole nested chain. So the dispatch
    /// here is deliberately hung off the FIRST effect, where the outer list still
    /// has entries to protect.
    func testNestedEventsAppendInsteadOfInterleaving() {
        var seen: [Effect] = []
        m.send(.startDictation(settings: settings(), cleanupConfigured: true, live: false)) { effect in
            seen.append(effect)
            if case .trace = effect { self.m.send(.recorderStarted(gen: 1)) { seen.append($0) } }
        }
        XCTAssertEqual(seen, [
            .captureAccepted(session), .trace(.fnDown),
            .warmCleanupEndpoint, .applyPreferencesAndStartCapture(settings()),  // still first
            .menuBar(.recording), .hud(.listening(command: false)), .playSound(.start),
            .sampleFocus(gen: 1),
        ])
    }

    /// And the seam as the shell actually wires it: recorder.start() reports
    /// `.recorderStarted`, the focus probe reports `.focusSampled`, and the whole
    /// fn-down sequence still comes out warm-request first, chime before the
    /// ~50 ms AX probe, model load and stream loop last.
    func testFnDownRunsWarmRequestFirstAndProbesFocusBehindTheChime() {
        drive(.startDictation(settings: settings(), cleanupConfigured: true, live: false))
        var acceptance = session
        acceptance.focus = .none // accepted before the post-start focus sample
        XCTAssertEqual(order, [
            .captureAccepted(acceptance), .trace(.fnDown), .warmCleanupEndpoint, .applyPreferencesAndStartCapture(settings()),
            .menuBar(.recording), .hud(.listening(command: false)), .playSound(.start),
            .sampleFocus(gen: 1),                                 // AX probe behind the chime
            .captureAcknowledged(session), .ensureModelLoaded, .startStreamLoop(gen: 1, dictionary: [], preview: false),
        ])
        XCTAssertEqual(m.state, .recording(session))
    }

    var order: [Effect] = []

    /// The shell's dispatch loop, wired exactly as Dictation.swift wires it.
    func drive(_ event: Event) {
        m.send(event) { effect in
            self.order.append(effect)
            switch effect {
            case .applyPreferencesAndStartCapture: self.drive(.recorderStarted(gen: self.m.gen))
            case let .sampleFocus(gen): self.drive(.focusSampled(gen: gen, focus: .editable))
            default: break
            }
        }
    }

    func testMicFailureShowsWarningAndStillConsumesTheGeneration() {
        _ = m.handle(.startDictation(settings: settings(), cleanupConfigured: true, live: false))
        let s = session
        XCTAssertEqual(m.handle(.recorderFailed(gen: 1, message: "noInputFormat")),
                       [.finalResult(s, .failure(.unavailable)), .menuBar(.warning), .hud(.error("Mic failed")),
                        .log("Parla mic start failed: noInputFormat")])
        XCTAssertEqual(m.state, .idle)
        XCTAssertEqual(m.gen, 1)
    }

    // MARK: - Instant finalize, cleaned swap behind it (ISSUES #5)

    func testPolishIsIssuedAfterTheLandingKeystrokes() {
        let s = startDictation()
        _ = m.handle(.stopRequested)
        let fx = m.handle(.transcribed(s, raw: "hello world", probe: probe()))
        let landed = Landed(landing: .field, raw: "hello world", insertText: "hello world",
                            bundleID: "com.apple.TextEdit", appName: "TextEdit")
        XCTAssertEqual(quiet(fx), [.insertText("hello world", original: original(s, "hello world")), .hud(.polishing), .trace(.landed),
                                   .polish(s, landed), .playSound(.finish)])
        // The contract is the ORDER: keystrokes on screen, then the POST.
        XCTAssertLessThan(fx.firstIndex(of: .insertText("hello world", original: original(s, "hello world")))!,
                          fx.firstIndex(of: .polish(s, landed))!)
        XCTAssertEqual(m.state, .polishing(gen: 1))

        let plan = LiveTyper.swapPlan(raw: "hello world", cleaned: "Hello, world.")!
        XCTAssertEqual(quiet(m.handle(.cleanReady(s, landed, text: "Hello, world.",
                                                  failure: nil, focus: .editable))), [
            .replaceTailIfOurs(expect: "hello world", erase: plan.eraseTail.count,
                               append: plan.replacement, verifiedHUD: .done,
                               unverifiedHUD: .cleanedInHistory),
            .trace(.cleanedSwapped),
            .appendHistory(raw: "hello world", cleaned: "Hello, world.", appName: "TextEdit"),
            .flushTrace, .menuBar(.idle), .releaseModelIfPolicyImmediate,
        ])
        XCTAssertEqual(m.state, .idle)
    }

    func testCleanupFailureKeepsRawAndShowsTheReason() {
        let s = startDictation()
        _ = m.handle(.stopRequested)
        _ = m.handle(.transcribed(s, raw: "hello world", probe: probe()))
        let landed = Landed(landing: .field, raw: "hello world", insertText: "hello world",
                            bundleID: "com.apple.TextEdit", appName: "TextEdit")
        // Pipeline's raw fallback returns the transcript unchanged ⇒ no swap plan.
        let fx = quiet(m.handle(.cleanReady(s, landed, text: "hello world",
                                            failure: "cleanup timed out", focus: .editable)))
        XCTAssertEqual(fx.first, .hud(.rawFallback("cleanup timed out")))
        XCTAssertFalse(fx.contains { if case .replaceTailIfOurs = $0 { return true }; return false })
        // A failed cleanup is never stored as the cleaned version — asserted on a
        // result that DIFFERS from the raw, because above the two are equal and
        // history would drop `cleaned` on the raw-match clause alone. Only this
        // delivery notices if the `failure == nil` half of that clause goes away.
        XCTAssertTrue(quiet(m.handle(.cleanReady(s, landed, text: "Hello, world.",
                                                 failure: "cleanup timed out", focus: .editable)))
            .contains(.appendHistory(raw: "hello world", cleaned: nil, appName: "TextEdit")))
    }

    func testTerminalFlatteningAppliesToBothSidesOfTheSwap() {
        let s = startDictation()
        _ = m.handle(.stopRequested)
        let fx = m.handle(.transcribed(s, raw: "ls -la\nthen exit",
                                       probe: probe(bundleID: "com.apple.Terminal", appName: "Terminal")))
        XCTAssertTrue(fx.contains(.insertText("ls -la then exit", original: original(s, "ls -la\nthen exit"))))
        guard case .polish(_, let landed)? = fx.first(where: {
            if case .polish = $0 { return true }; return false
        }) else { return XCTFail("no polish") }
        XCTAssertEqual(landed.insertText, "ls -la then exit")
        XCTAssertEqual(landed.raw, "ls -la\nthen exit")   // history keeps the real transcript

        let swap = quiet(m.handle(.cleanReady(s, landed, text: "ls -la\nthen exit please",
                                              failure: nil, focus: .editable)))
        guard case .replaceTailIfOurs(let expect, _, let append, _, _)? = swap.first else {
            return XCTFail("no swap: \(swap)")
        }
        XCTAssertEqual(expect, "ls -la then exit")        // diffed flattened-vs-flattened
        XCTAssertFalse(append.contains("\n"))
    }

    // MARK: - Live-typed diff finalize (ISSUES #6, #7)

    func testVerifiedDiffFinalizeReplacesOnlyTheDivergingTail() {
        let s = startDictation(live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "hello"))
        XCTAssertEqual(m.typedLedger, "hello")
        XCTAssertEqual(m.handle(.stopRequested).last, .transcribeFinal(s, typedLedger: "hello"))
        let fx = quiet(m.handle(.transcribed(s, raw: "hello world",
                                             probe: probe(typedIsOurs: true))))
        XCTAssertEqual(fx.first, .replaceTailIfOurs(expect: "hello", erase: 0, append: " world",
                                                    verifiedHUD: .polishing, unverifiedHUD: .polishing))
        XCTAssertTrue(fx.contains(.playSound(.finish)))
        XCTAssertEqual(m.typedLedger, "")   // cleared at landing, never at fn-down
    }

    func testUnverifiedDiffFinalizeDemotesToHistoryAndTypesNothing() {
        let s = startDictation(settings(history: true), cleanup: false, live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "helo"))
        _ = m.handle(.stopRequested)
        let fx = quiet(m.handle(.transcribed(s, raw: "hello world", probe: probe(typedIsOurs: false))))
        XCTAssertEqual(fx, [.trace(.landed), .playSound(.finish),
                            .appendHistory(raw: "hello world", cleaned: nil, appName: "TextEdit"),
                            .offerCopy("hello world", generation: s.gen),
                            .flushTrace, .menuBar(.idle), .releaseModelIfPolicyImmediate])
        XCTAssertFalse(fx.contains { if case .replaceTailIfOurs = $0 { return true }; return false })
    }

    /// The same demotion with history off: no durable landing at all, so the
    /// "landed" sound must not play.
    func testUnverifiedDiffFinalizeWithHistoryOffIsSilent() {
        let s = startDictation(settings(history: false), cleanup: false, live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "helo"))
        _ = m.handle(.stopRequested)
        let fx = quiet(m.handle(.transcribed(s, raw: "hello world", probe: probe(typedIsOurs: false))))
        XCTAssertTrue(fx.contains(.offerCopy("hello world", generation: s.gen)))
        XCTAssertFalse(fx.contains(.playSound(.finish)))
        XCTAssertFalse(fx.contains { if case .appendHistory = $0 { return true }; return false })
    }

    func testStreamedTextAlreadyFinalEmitsNoKeystrokes() {
        let s = startDictation(cleanup: false, live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "hello world"))
        _ = m.handle(.stopRequested)
        let fx = quiet(m.handle(.transcribed(s, raw: "hello world", probe: probe(typedIsOurs: false))))
        XCTAssertEqual(fx.first, .hud(.done))   // landed in the field: nothing to do
        XCTAssertTrue(fx.contains(.playSound(.finish)))
        XCTAssertEqual(fx.filter { if case .insertText = $0 { return true }; return false }, [])
    }

    func testNoFocusNeverTypesIntoTheVoid() {
        let s = startDictation(cleanup: false, focus: .none)
        _ = m.handle(.stopRequested)
        let fx = quiet(m.handle(.transcribed(s, raw: "hello world", probe: probe(.none))))
        XCTAssertTrue(fx.contains(.offerCopy("hello world", generation: s.gen)))
        XCTAssertEqual(fx.filter { if case .insertText = $0 { return true }; return false }, [])
    }

    func testNoFieldWithHistoryOffOffersTheFinalTextWithoutInsertingOrSaving() {
        var settings = settings(history: false)
        settings.keepLastOriginalEnabled = false
        settings.replacements = [.init(source: "hello", replacement: "hi")]
        let s = startDictation(settings, cleanup: false, focus: .none)
        _ = m.handle(.stopRequested)
        let fx = m.handle(.transcribed(s, raw: "hello world", probe: probe(.none)))
        XCTAssertTrue(fx.contains(.offerCopy("hi world", generation: s.gen)))
        XCTAssertFalse(fx.contains {
            switch $0 { case .insertText, .appendHistory, .hud(.error): return true; default: return false }
        })
    }

    func testNoFieldWaitsForCleanupAndOffersOnlyTheFinalResultOnce() throws {
        for history in [false, true] {
            let s = startDictation(settings(history: history))
            let fx = m.handle(.transcribed(s, raw: "hello", probe: .init(focus: .none, deferInsertionUntilClean: true)))
            XCTAssertFalse(fx.contains { if case .offerCopy = $0 { return true }; return false })
            let landed = try XCTUnwrap(fx.compactMap { if case .polish(_, let l) = $0 { return l }; return nil }.first)
            let event = Event.cleanReady(s, landed, text: "Hello!", failure: nil, focus: .none)
            let result = m.handle(event)
            XCTAssertTrue(result.contains(.offerCopy("Hello!", generation: s.gen)))
            XCTAssertEqual(result.contains { if case .appendHistory = $0 { return true }; return false }, history)
            XCTAssertFalse(m.handle(event).contains { if case .offerCopy = $0 { return true }; return false })
        }
    }

    func testUndeliveredCopyExcludesSecureInsertionOnlyStaleAndOversizedResults() {
        for landing in [Landing.pending, .history] {
            let landed = Landed(landing: landing, raw: "raw", insertText: "", bundleID: nil, appName: nil)
            for reason in ["secure", "insertionOnly", "stale", "oversized", "empty"] {
                let s = startDictation()
                if reason == "insertionOnly" { s.surroundingTextRun.willSend() }
                if reason == "stale" { startDictation() }
                let text = reason == "oversized" ? String(repeating: "x", count: OriginalDictationContext.maximumBytes + 1)
                    : reason == "empty" ? " " : "final"
                let fx = m.handle(.cleanReady(s, landed, text: text, failure: nil, focus: reason == "secure" ? .secure : .none))
                XCTAssertFalse(fx.contains { if case .offerCopy = $0 { return true }; return false }, reason)
                if reason == "secure" {
                    XCTAssertEqual(fx.contains(.appendHistory(raw: "raw", cleaned: "final", appName: nil)), landing == .history)
                    XCTAssertEqual(fx.contains(.hud(.savedToHistory)), landing == .history)
                }
            }
        }
    }

    func testSecureFocusAfterHistoryLandingReportsDiscardWithHistoryOff() {
        let s = startDictation(settings(history: false))
        let landed = Landed(landing: .history, raw: "raw", insertText: "", bundleID: nil, appName: nil)
        let fx = m.handle(.cleanReady(s, landed, text: "final", failure: nil, focus: .secure))
        XCTAssertTrue(fx.contains(.hud(.error("No text field and History is off — text discarded"))))
        XCTAssertFalse(fx.contains {
            switch $0 { case .insertText, .offerCopy, .appendHistory: return true; default: return false }
        })
    }

    /// Logs now land in a plain file (~/Library/Logs/Parla.log), which outlives
    /// "history off". What was said must not ride along.
    func testTheTranscriptNeverReachesTheLog() {
        let s = startDictation(cleanup: false)
        _ = m.handle(.stopRequested)
        let fx = m.handle(.transcribed(s, raw: "my secret plan", probe: probe()))
        XCTAssertTrue(fx.contains(.insertText("my secret plan", original: original(s, "my secret plan"))))
        for case .log(let line) in fx {
            XCTAssertFalse(line.contains("secret"), line)
        }
    }

    func testOpaqueFieldStillGetsASingleInsert() {
        let s = startDictation(cleanup: false, focus: .unknown)
        _ = m.handle(.stopRequested)
        XCTAssertTrue(m.handle(.transcribed(s, raw: "hello world", probe: probe(.unknown)))
            .contains(.insertText("hello world", original: original(s, "hello world"))))
    }

    /// The landing branches on the focus resolved AT LANDING, not the fn-down
    /// latch: a click never cancels a dictation and hands-free exists so the
    /// user can move around while speaking.
    func testLandingUsesFocusResolvedAtLandingNotTheLatch() {
        // Latched editable, but focus moved to a web page/file list by landing:
        // typing there fires the transcript into single-letter shortcuts.
        var s = startDictation(cleanup: false, focus: .editable)
        _ = m.handle(.stopRequested)
        var fx = quiet(m.handle(.transcribed(s, raw: "hello world", probe: probe(.none))))
        XCTAssertEqual(fx.filter { if case .insertText = $0 { return true }; return false }, [])
        XCTAssertTrue(fx.contains(.offerCopy("hello world", generation: s.gen)))
        // Latched none, but the user clicked into a field while speaking: the
        // transcript belongs in the field they are looking at, not history.
        s = startDictation(cleanup: false, focus: .none)
        _ = m.handle(.stopRequested)
        fx = quiet(m.handle(.transcribed(s, raw: "hello world", probe: probe(.editable))))
        XCTAssertTrue(fx.contains(.insertText("hello world", original: original(s, "hello world"))))
    }

    func testEmptyTranscriptUndoesTheStreamedTextAndHidesTheHUD() {
        let s = startDictation(live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "hel"))
        _ = m.handle(.stopRequested)
        XCTAssertEqual(quiet(m.handle(.transcribed(s, raw: nil, probe: probe()))),
                       [.eraseTypedIfOurs(expect: "hel"), .hideHUD,
                        .flushTrace, .menuBar(.idle), .releaseModelIfPolicyImmediate])
        XCTAssertEqual(m.state, .idle)
    }

    // MARK: - HUD streaming preview (Tier 2 #1)

    /// The preview is UI and nothing else: it shows in the pill, and it leaves no
    /// mark on the ledger, on history, or on the transcript that lands.
    func testStreamPreviewOnlyDrawsTheHUD() {
        let s = startDictation()
        XCTAssertEqual(m.handle(.streamPreview(gen: 1, text: "hello wor")), [.hud(.preview("hello wor"))])
        XCTAssertEqual(m.typedLedger, "")
        _ = m.handle(.stopRequested)
        // Preview text is not a transcript: an empty raw still finalizes as empty.
        XCTAssertEqual(quiet(m.handle(.transcribed(s, raw: nil, probe: probe()))),
                       [.hideHUD, .flushTrace, .menuBar(.idle), .releaseModelIfPolicyImmediate])
    }

    func testStreamPreviewIsDroppedWhenStaleEmptyOrNotRecording() {
        startDictation()
        XCTAssertEqual(m.handle(.streamPreview(gen: 0, text: "old")), [])   // previous dictation
        XCTAssertEqual(m.handle(.streamPreview(gen: 1, text: "")), [])      // would blank the pill
        _ = m.handle(.stopRequested)                                        // no longer recording
        XCTAssertEqual(m.handle(.streamPreview(gen: 1, text: "late")), [])
    }

    /// The gate the shadow-stream fix depends on: the loop only learns to run its
    /// tail pass early when the user opted into previews.
    func testStreamLoopIsToldWhetherPreviewsAreOn() {
        XCTAssertFalse(Settings().streamPreviewEnabled)   // costs GPU every dictation: opt-in
        var set = settings()
        set.streamPreviewEnabled = true
        _ = m.handle(.startDictation(settings: set, cleanupConfigured: true, live: false))
        _ = m.handle(.recorderStarted(gen: 1))
        XCTAssertEqual(m.handle(.focusSampled(gen: 1, focus: .editable)),
                       [.captureAcknowledged(session), .ensureModelLoaded, .startStreamLoop(gen: 1, dictionary: [], preview: true)])
    }

    // MARK: - Cancel

    func testCancelMidRecordingStopsErasesAndClears() {
        startDictation(live: true)
        let operation = { if case .recording(let s) = m.state { return s.operation }; fatalError("not recording") }()
        _ = m.handle(.streamTyped(gen: 1, text: "hello"))
        XCTAssertEqual(quiet(m.handle(.cancelRequested(silent: false))),
                       [.abortOperation(operation), .stopCapture(discard: true), .playSound(.cancel),
                        .eraseTypedIfOurs(expect: "hello"), .discardStreamWindow,
                        .hud(.cancelled), .menuBar(.idle)])
        XCTAssertEqual(m.state, .idle)
        XCTAssertEqual(m.typedLedger, "")
    }

    func testShortTapDiscardsSilentlyAndNeverTranscribes() {
        startDictation()
        let operation = { if case .recording(let s) = m.state { return s.operation }; fatalError("not recording") }()
        let fx = m.handle(.cancelRequested(silent: true))
        XCTAssertEqual(quiet(fx), [.abortOperation(operation), .stopCapture(discard: true), .discardStreamWindow,
                                   .hideHUD, .menuBar(.idle)])
        XCTAssertFalse(fx.contains { if case .transcribeFinal = $0 { return true }; return false })
        XCTAssertFalse(fx.contains { if case .transcribeCommand = $0 { return true }; return false })
        XCTAssertFalse(fx.contains(.playSound(.cancel)))
        XCTAssertEqual(m.state, .idle)
    }

    /// Cancel consumes a generation, so a streaming pass that was already sitting
    /// on its MainActor hop cannot report back and re-fill the ledger with text
    /// the cancel just erased — which the next dictation's finalize would then
    /// try to erase a second time.
    func testLateStreamTypedAfterCancelCannotResurrectTheLedger() {
        startDictation(live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "hello"))
        XCTAssertTrue(m.handle(.cancelRequested(silent: false))
            .contains(.eraseTypedIfOurs(expect: "hello")))
        XCTAssertEqual(m.handle(.streamTyped(gen: 1, text: "hello there")), [])
        XCTAssertEqual(m.typedLedger, "")

        // …and the next dictation's finalize has nothing of the cancelled one to
        // erase.
        let s = startDictation(cleanup: false)
        _ = m.handle(.stopRequested)
        let fx = m.handle(.transcribed(s, raw: "new text", probe: probe()))
        XCTAssertTrue(fx.contains(.insertText("new text", original: original(s, "new text"))))
        XCTAssertFalse(fx.contains { if case .eraseTypedIfOurs = $0 { return true }; return false })
    }

    func testCancelWithNothingStreamedEmitsNoDelete() {
        startDictation()
        let fx = m.handle(.cancelRequested(silent: false))
        XCTAssertFalse(fx.contains { if case .eraseTypedIfOurs = $0 { return true }; return false })
    }

    /// Tightening over today's behaviour: an Esc after the capture already
    /// finalized used to play the cancel sound over a session that is finishing.
    func testCancelIsIgnoredOnceTheCaptureIsDone() {
        startDictation()
        _ = m.handle(.stopRequested)
        XCTAssertEqual(m.handle(.cancelRequested(silent: false)), [])
        XCTAssertEqual(m.handle(.cancelRequested(silent: true)), [])
        XCTAssertEqual(m.handle(.handsFreeLatched), [])
        XCTAssertEqual(m.handle(.stopRequested), [])
    }

    // MARK: - Hands-free (ISSUES #8)

    func testHandsFreeLatchRelabelsAndKeepsRecording() {
        let s = startDictation()
        XCTAssertEqual(m.handle(.handsFreeLatched), [.hud(.handsFree), .playSound(.latch)])
        XCTAssertEqual(m.state, .recording(s))
        XCTAssertTrue(m.isCapturing)
    }

    /// All four hands-free exits are resolved inside HotkeyMonitor's own pure
    /// machine, so this drives the real monitor and checks the dictation machine
    /// ends up in the right state for each — fn press, Space, Return, Esc.
    func testEveryHandsFreeExitEndsTheDictation() {
        for (label, exit) in exits {
            let machine = DictationSession()
            let monitor = HotkeyMonitor()
            var fx: [Effect] = []
            monitor.onEdge = { edge in
                guard let event = self.event(for: edge) else { return }
                fx += machine.handle(event)
                if case .startDictation = event {
                    fx += machine.handle(.recorderStarted(gen: machine.gen))
                    fx += machine.handle(.focusSampled(gen: machine.gen, focus: .editable))
                }
            }
            monitor.handle(keyCode: 63, modifiers: [.fn], at: 0)          // fn down
            _ = monitor.keyDown(keyCode: 49, modifiers: [.fn], at: 0.5)   // fn+Space: latch
            XCTAssertTrue(fx.contains(.hud(.handsFree)), label)
            exit(monitor)
            if label == "esc" {
                XCTAssertEqual(machine.state, .idle, label)
                XCTAssertTrue(fx.contains(.hud(.cancelled)), label)
            } else {
                XCTAssertTrue(fx.contains { if case .transcribeFinal = $0 { return true }; return false },
                              label)
                if case .transcribing = machine.state {} else { XCTFail("\(label): \(machine.state)") }
            }
        }
    }

    var exits: [(String, (HotkeyMonitor) -> Void)] {
        [("fn", { $0.handle(keyCode: 63, modifiers: [.fn], at: 2) }),
         ("space", { _ = $0.keyDown(keyCode: 49, at: 2) }),
         ("return", { _ = $0.keyDown(keyCode: 36, at: 2) }),
         ("esc", { _ = $0.keyDown(keyCode: 53, at: 2) })]
    }

    /// The shell's edge → event mapping, mirrored here so the integration test
    /// above exercises the same wiring main.swift will use.
    func event(for edge: HotkeyMonitor.Edge) -> Event? {
        switch edge {
        case .down(let command):
            return command
                ? .startCommand(settings: settings(), cleanupConfigured: true,
                                focus: .editable, selection: "the cat")
                : .startDictation(settings: settings(), cleanupConfigured: true, live: false)
        case .up(let short): return short ? .cancelRequested(silent: true) : .stopRequested
        case .cancel: return .cancelRequested(silent: false)
        case .handsFree: return .handsFreeLatched
        case .runSelectedPreset: return .startSavedPreset(settings: settings(), cleanupConfigured: true,
                                                        selection: "the cat", target: .init(focus: .editable))
        case .pasteLast, .openScratchpad, .toggleNote, .dismiss: return nil   // never touch dictation state
        }
    }

    // MARK: - Capture ended by itself (10-minute cap, mic gone)

    func testCaptureEndedMatchesFnUpMinusTheFnUpStamp() {
        let a = DictationSession(), b = DictationSession()
        for machine in [a, b] {
            _ = machine.handle(.startDictation(settings: settings(), cleanupConfigured: true, live: false))
            _ = machine.handle(.recorderStarted(gen: 1))
            _ = machine.handle(.focusSampled(gen: 1, focus: .editable))
        }
        let byFnUp = a.handle(.stopRequested)
        let byEnd = quiet(b.handle(.captureEnded(gen: 1, reason: .sampleLimit)))
        XCTAssertEqual(byEnd.dropLast(), byFnUp.filter { $0 != .trace(.fnUp) }.dropLast())
        guard case .transcribeFinal(let stopped, let stoppedLedger) = byFnUp.last,
              case .transcribeFinal(let ended, let endedLedger) = byEnd.last else { return XCTFail("Missing finalization") }
        XCTAssertEqual(stopped.gen, ended.gen); XCTAssertEqual(stopped.settings, ended.settings)
        XCTAssertEqual(stopped.recognition, ended.recognition); XCTAssertEqual(stoppedLedger, endedLedger)
        XCTAssertEqual(a.state, .transcribing(stopped)); XCTAssertEqual(b.state, .transcribing(ended))
        XCTAssertTrue(b.handle(.captureEnded(gen: 1, reason: .sampleLimit)).isEmpty) // not twice
    }

    /// The shell reads the generation on the tap thread as the capture ends (out
    /// of the capture mirror), NOT at delivery time — so this guard is real: an
    /// fn-down that lands between the mic dying and the hop running must not let
    /// the dead capture finalize the dictation that just started.
    func testStaleCaptureEndCannotFinalizeANewerSession() {
        startDictation()
        _ = m.handle(.stopRequested)
        startDictation()                     // gen 2 is recording
        XCTAssertEqual(m.handle(.captureEnded(gen: 1, reason: .deviceLost)), [])
        // 0 is the mirror's "nobody holds the mic" sentinel — an end that arrives
        // after the capture already stopped finalizes nothing either.
        XCTAssertEqual(m.handle(.captureEnded(gen: 0, reason: .deviceLost)), [])
        XCTAssertEqual(m.state, .recording(session))
    }

    // MARK: - Secure fields

    func testSecureFocusRefusesAfterStartWithoutRoutingThroughCancel() {
        _ = m.handle(.startDictation(settings: settings(), cleanupConfigured: true, live: false))
        _ = m.handle(.recorderStarted(gen: 1))
        let s = session
        let fx = m.handle(.focusSampled(gen: 1, focus: .secure))
        XCTAssertEqual(fx, [.finalResult(s, .failure(.secure)), .stopCapture(discard: true),
                            .secureRefusal("Not supported in password fields"), .menuBar(.idle)])
        XCTAssertFalse(fx.contains(.hideHUD))   // a queued hide would wipe the toast
        XCTAssertFalse(fx.contains { if case .startStreamLoop = $0 { return true }; return false })
        XCTAssertEqual(m.state, .idle)
    }

    func testSecureFocusRefusesCommandModeBeforeAnyRecording() {
        XCTAssertEqual(m.handle(.startCommand(settings: settings(), cleanupConfigured: true,
                                              focus: .secure, selection: "the cat")),
                       [.secureRefusal("Not available in password fields")])
        XCTAssertEqual(m.state, .idle)
        XCTAssertEqual(m.gen, 0)
    }

    func testNoSelectionRefusesCommandMode() {
        XCTAssertEqual(m.handle(.startCommand(settings: settings(), cleanupConfigured: true,
                                              focus: .editable, selection: nil)),
                       [.hud(.error("Select text first"))])
        XCTAssertEqual(m.gen, 0)
    }

    /// The headline safety property: focus moved into a password field between
    /// fn-down and landing ⇒ the transcript reaches nothing, not even a log.
    func testSecureAtLandingLeaksTheTranscriptNowhere() {
        let secret = "hunter2 correct horse"
        let s = startDictation(live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "hun"))
        _ = m.handle(.stopRequested)
        let fx = m.handle(.transcribed(s, raw: secret, probe: probe(.secure, typedIsOurs: true)))
        XCTAssertEqual(quiet(fx), [.secureRefusal("Not supported in password fields"),
                                   .flushTrace, .menuBar(.idle), .releaseModelIfPolicyImmediate])
        for effect in fx {
            switch effect {
            case .log(let line): XCTAssertFalse(line.contains(secret), line)
            case .insertText, .appendHistory, .polish, .replaceTailIfOurs:
                XCTFail("secure drop emitted \(effect)")
            default: break
            }
        }
        XCTAssertEqual(m.typedLedger, "")   // still cleared on the drop
    }

    func testSecureAtSwapNeverTypesTheCleanedText() {
        let s = startDictation()
        _ = m.handle(.stopRequested)
        _ = m.handle(.transcribed(s, raw: "hello world", probe: probe()))
        let landed = Landed(landing: .field, raw: "hello world", insertText: "hello world",
                            bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let fx = quiet(m.handle(.cleanReady(s, landed, text: "Hello, world.",
                                            failure: nil, focus: .secure)))
        XCTAssertEqual(fx.first, .hud(.cleanedInHistory))
        XCTAssertFalse(fx.contains { if case .replaceTailIfOurs = $0 { return true }; return false })
    }

    // MARK: - Generation discipline

    func testStaleEmptyTranscriptCannotHideTheNewerRecordingHUD() {
        for live in [false, true] {
            let old = startDictation(live: live)
            if live { _ = m.handle(.streamTyped(gen: old.gen, text: "hel")) }
            _ = m.handle(.stopRequested)
            let newer = startDictation()

            let fx = m.handle(.transcribed(old, raw: nil, probe: probe()))
            let expected: [Effect] = live ? [.eraseTypedIfOurs(expect: "hel"), .flushTrace] : [.flushTrace]
            XCTAssertEqual(quiet(fx), expected)
            XCTAssertEqual(m.state, .recording(newer))
            XCTAssertEqual(m.gen, newer.gen)
            XCTAssertEqual(m.typedLedger, "")
        }
    }

    func testStaleEmptyCommandCannotReplaceTheNewerRecordingHUD() {
        for instruction in ["", "  \n "] {
            let old = command()
            let newer = startDictation()

            let fx = m.handle(.commandHeard(old, instruction: instruction))
            XCTAssertEqual(quiet(fx), [])
            XCTAssertEqual(m.state, .recording(newer))
            XCTAssertEqual(m.gen, newer.gen)
        }
    }

    func testStaleUnavailableLegCannotReplaceTheNewerRecordingHUD() {
        for isCommand in [false, true] {
            let old: Session
            if isCommand {
                old = command()
            } else {
                old = startDictation()
                _ = m.handle(.stopRequested)
            }
            let newer = startDictation()

            let fx = m.handle(.legUnavailable(old, message: "No whisper model"))
            XCTAssertEqual(quiet(fx), isCommand ? [] : [.flushTrace])
            XCTAssertEqual(m.state, .recording(newer))
            XCTAssertEqual(m.gen, newer.gen)
        }
    }

    func testStaleInvalidTransformCannotReplaceTheNewerRecordingHUD() {
        for history in [false, true] {
            for text in ["", "  \n ", String(repeating: "x", count: 2001)] {
                let old = command(history: history)
                let newer = startDictation()

                let fx = m.handle(.transformReady(old, text: text,
                                                 probe: TransformProbe(focus: .editable,
                                                                       selectionStillMatches: true, destinationStillMatches: true)))
                // Invalid output is discarded; enabled history retains its original source.
                XCTAssertEqual(quiet(fx), history ? [transformHistory(source: "teh cat", result: nil, outcome: .failed)] : [])
                XCTAssertEqual(m.state, .recording(newer))
                XCTAssertEqual(m.gen, newer.gen)
            }
        }
    }

    /// The raw landing is deliberately NOT gen-gated — the user spoke that text,
    /// so it lands — but the menu bar and the model unload belong to whoever is
    /// recording now.
    func testStaleTranscriptStillLandsButNeverTouchesTheNewerSession() {
        let old = startDictation(cleanup: false)
        _ = m.handle(.stopRequested)
        startDictation()                                  // gen 2 takes over
        let fx = m.handle(.transcribed(old, raw: "old text", probe: probe()))
        XCTAssertTrue(fx.contains(.insertText("old text", original: original(old, "old text"))))
        XCTAssertTrue(fx.contains(.appendHistory(raw: "old text", cleaned: nil, appName: "TextEdit")))
        XCTAssertFalse(fx.contains(.menuBar(.idle)))
        XCTAssertFalse(fx.contains(.releaseModelIfPolicyImmediate))
        XCTAssertTrue(fx.contains(.flushTrace))
        XCTAssertEqual(m.state, .recording(session))      // untouched by the old session
        XCTAssertEqual(m.gen, 2)
    }

    func testStaleCleanReadyRecordsHistoryButFiresNoKeystrokesAndNoHUD() {
        let old = startDictation()
        _ = m.handle(.stopRequested)
        _ = m.handle(.transcribed(old, raw: "hello world", probe: probe()))
        let landed = Landed(landing: .field, raw: "hello world", insertText: "hello world",
                            bundleID: "com.apple.TextEdit", appName: "TextEdit")
        startDictation()                                  // gen 2 owns the field now
        let fx = m.handle(.cleanReady(old, landed, text: "Hello, world.", failure: nil, focus: .editable))
        XCTAssertEqual(quiet(fx), [.trace(.cleanedSwapped),
                                   .appendHistory(raw: "hello world", cleaned: "Hello, world.",
                                                  appName: "TextEdit"),
                                   .flushTrace])
        XCTAssertFalse(fx.contains { if case .hud = $0 { return true }; return false })
        XCTAssertFalse(fx.contains { if case .replaceTailIfOurs = $0 { return true }; return false })
        XCTAssertEqual(m.state, .recording(session))
    }

    /// A refused command must not consume a generation — doing so would silently
    /// invalidate the in-flight polish of the dictation before it.
    func testRefusedCommandDoesNotInvalidateAnInFlightPolish() {
        let s = startDictation()
        _ = m.handle(.stopRequested)
        _ = m.handle(.transcribed(s, raw: "hello world", probe: probe()))
        let landed = Landed(landing: .field, raw: "hello world", insertText: "hello world",
                            bundleID: "com.apple.TextEdit", appName: "TextEdit")
        _ = m.handle(.startCommand(settings: settings(), cleanupConfigured: true,
                                   focus: .secure, selection: "x"))
        _ = m.handle(.startCommand(settings: settings(), cleanupConfigured: true,
                                   focus: .editable, selection: nil))
        let fx = m.handle(.cleanReady(s, landed, text: "Hello, world.", failure: nil, focus: .editable))
        XCTAssertTrue(fx.contains { if case .replaceTailIfOurs = $0 { return true }; return false },
                      "the swap must still fire: \(fx)")
    }

    func testStreamTypedFromAStaleLoopIsIgnored() {
        startDictation(live: true)
        _ = m.handle(.streamTyped(gen: 1, text: "hello"))
        startDictation(live: true)                        // gen 2
        XCTAssertEqual(m.handle(.streamTyped(gen: 1, text: "hello from the past")), [])
        XCTAssertEqual(m.typedLedger, "hello")            // NOT reset at fn-down (I9)
    }

    func testANewDictationAlwaysWinsFromEveryState() {
        let reaches: [() -> Void] = [
            { _ = self.startDictation() },
            { _ = self.startDictation(); _ = self.m.handle(.stopRequested) },
        ]
        for reach in reaches {
            reach()
            let before = m.gen
            _ = m.handle(.startDictation(settings: settings(), cleanupConfigured: true, live: false))
            XCTAssertEqual(m.gen, before + 1)
            if case .starting = m.state {} else { XCTFail("\(m.state)") }
        }
    }

    // MARK: - Command / transform mode

    func testCommandModeTransformsTheSelection() {
        let set = settings()
        XCTAssertEqual(m.handle(.startCommand(settings: set, cleanupConfigured: true,
                                              focus: .editable, selection: "teh cat")),
                       [.captureAccepted(session), .applyPreferencesAndStartCapture(set)])
        XCTAssertEqual(m.handle(.recorderStarted(gen: 1)),
                       [.ensureModelLoaded, .captureAcknowledged(session), .menuBar(.recording), .hud(.listening(command: true)),
                        .playSound(.start)])
        let s = session
        XCTAssertEqual(quiet(m.handle(.stopRequested)),
                       [.trace(.fnUp), .stopCapture(discard: false), .menuBar(.busy),
                        .hud(.transcribing), .transcribeCommand(s)])
        XCTAssertEqual(m.handle(.commandHeard(s, instruction: " fix the typo ")),
                       [.transform(s, instruction: "fix the typo")])
        // Trim-only, never the sanitizer: "put this in quotes" returns a quoted
        // string, and stripping the pair would retype the selection unchanged
        // under a "✓ Pasted".
        let fx = quiet(m.handle(.transformReady(s, text: " \"the cat\" ",
                                                probe: TransformProbe(focus: .editable,
                                                                      selectionStillMatches: true, destinationStillMatches: true))))
        XCTAssertEqual(fx, [.insertText("\"the cat\"", historyEnabled: true),
                            transformHistory(source: "teh cat", result: "\"the cat\"", outcome: .completed),
                            .playSound(.finish), .hud(.done),
                            .menuBar(.idle), .releaseModelIfPolicyImmediate])
        XCTAssertFalse(fx.contains(.flushTrace))   // transforms aren't in the latency trace
        XCTAssertEqual(m.state, .idle)
    }

    func testNoCommandHeardEndsTheTransform() {
        let s = command()
        XCTAssertEqual(quiet(m.handle(.commandHeard(s, instruction: "  \n "))),
                       [.hud(.error("No command heard")), .menuBar(.idle),
                        .releaseModelIfPolicyImmediate])
        XCTAssertEqual(m.state, .idle)
    }

    /// A transform never falls back to typing the spoken instruction.
    func testTransformFailuresTypeNothing() {
        for text in ["", "  \n ", String(repeating: "x", count: 2001)] {
            let s = command(selection: "teh cat")
            let fx = m.handle(.transformReady(s, text: text,
                                              probe: TransformProbe(focus: .editable,
                                                                    selectionStillMatches: true, destinationStillMatches: true)))
            XCTAssertEqual(quiet(fx), [.hud(.error("Transform failed")),
                                       transformHistory(source: "teh cat", result: nil, outcome: .failed),
                                       .menuBar(.idle), .releaseModelIfPolicyImmediate], text.prefix(8).description)
            XCTAssertFalse(fx.contains { if case .insertText = $0 { return true }; return false })
            XCTAssertEqual(m.state, .idle)
        }
    }

    func testTransformCeilingScalesWithTheSelection() {
        let long = String(repeating: "y", count: 2400)
        let s = command(selection: String(repeating: "a", count: 500))   // ceiling = 3000
        XCTAssertTrue(m.handle(.transformReady(s, text: long,
                                               probe: TransformProbe(focus: .editable,
                                                                     selectionStillMatches: true, destinationStillMatches: true)))
            .contains(.insertText(long, historyEnabled: true)))
    }

    func testTransformParksWhenTheSelectionChanged() {
        let s = command()
        let fx = quiet(m.handle(.transformReady(s, text: "the cat",
                                                probe: TransformProbe(focus: .editable,
                                                                      selectionStillMatches: false))))
        XCTAssertEqual(fx, [.hud(.savedToHistory), transformHistory(source: "teh cat", result: "the cat", outcome: .parked),
                            .menuBar(.idle), .releaseModelIfPolicyImmediate])
    }

    func testTransformParksWhenFocusMovedToASecureField() {
        let s = command()
        let fx = quiet(m.handle(.transformReady(s, text: "the cat",
                                                probe: TransformProbe(focus: .secure,
                                                                      selectionStillMatches: true, destinationStillMatches: true))))
        XCTAssertTrue(fx.contains(transformHistory(source: "teh cat", result: "the cat", outcome: .parked)))
        XCTAssertFalse(fx.contains { if case .insertText = $0 { return true }; return false })
    }

    func testTransformWithHistoryOffDiscardsHonestly() {
        let s = command(history: false)
        let fx = quiet(m.handle(.transformReady(s, text: "the cat",
                                                probe: TransformProbe(focus: .secure,
                                                                      selectionStillMatches: true, destinationStillMatches: true))))
        XCTAssertEqual(fx.first, .hud(.error("Couldn’t type it and History is off — text discarded")))
        XCTAssertFalse(fx.contains { if case .appendHistory = $0 { return true }; return false })
    }

    /// Stale transforms park to history but stay silent — the newer session owns
    /// the HUD. (Deliberately asymmetric with a stale cleaned swap, which shows
    /// nothing and stores nothing extra.)
    func testStaleTransformParksSilently() {
        let s = command()
        startDictation()                                   // gen 2
        let fx = quiet(m.handle(.transformReady(s, text: "the cat",
                                                probe: TransformProbe(focus: .editable,
                                                                      selectionStillMatches: true, destinationStillMatches: true))))
        XCTAssertEqual(fx, [transformHistory(source: "teh cat", result: "the cat", outcome: .parked)])
        XCTAssertEqual(m.state, .recording(session))
    }

    private func transformHistory(source: String, result: String?, outcome: TransformProvenance.Outcome) -> Effect {
        .appendTransformHistory(raw: source, cleaned: result, appName: nil,
                                operation: .init(origin: .spoken, outcome: outcome), metrics: nil)
    }

    /// fn-down → mic live, in command mode. Leaves the machine transcribing.
    @discardableResult
    func command(selection: String = "teh cat", history: Bool = true) -> Session {
        _ = m.handle(.startCommand(settings: settings(history: history), cleanupConfigured: true,
                                   focus: .editable, selection: selection))
        _ = m.handle(.recorderStarted(gen: m.gen))
        let s = session
        _ = m.handle(.stopRequested)
        return s
    }

    // MARK: - Legs that can't run

    func testMissingModelEndsEachLegWithItsOwnTail() {
        let s = startDictation()
        _ = m.handle(.stopRequested)
        XCTAssertEqual(m.handle(.legUnavailable(s, message: "No whisper model")),
                       [.finalResult(s, .failure(.unavailable)), .hud(.error("No whisper model")), .flushTrace, .menuBar(.idle),
                        .releaseModelIfPolicyImmediate])
        let c = command()
        XCTAssertEqual(m.handle(.legUnavailable(c, message: "Cleanup not configured")),
                       [.hud(.error("Cleanup not configured")), .menuBar(.idle),
                        .releaseModelIfPolicyImmediate])
    }

    // MARK: - Structural invariant (ISSUES #6)

    /// No effect in the vocabulary deletes without naming what it expects to
    /// find, and nothing ever emits a delete with an empty expectation (which
    /// would be a blind delete of somebody else's text).
    func testNoEffectEverDeletesBlind() {
        var all: [Effect] = []
        for (live, ours, raw) in [(true, true, "hello world"), (true, false, "hello world"),
                                  (false, false, "hello world"), (true, true, nil as String?)] {
            let machine = DictationSession()
            _ = machine.handle(.startDictation(settings: settings(), cleanupConfigured: true, live: live))
            _ = machine.handle(.recorderStarted(gen: 1))
            _ = machine.handle(.focusSampled(gen: 1, focus: .editable))
            all += machine.handle(.streamTyped(gen: 1, text: "helo"))
            let s: Session
            if case .recording(let r) = machine.state { s = r } else { return XCTFail("not recording") }
            all += machine.handle(.stopRequested)
            all += machine.handle(.transcribed(s, raw: raw, probe: probe(typedIsOurs: ours)))
            let cancelled = DictationSession()
            _ = cancelled.handle(.startDictation(settings: settings(), cleanupConfigured: true, live: live))
            _ = cancelled.handle(.recorderStarted(gen: 1))
            _ = cancelled.handle(.focusSampled(gen: 1, focus: .editable))
            all += cancelled.handle(.cancelRequested(silent: false))
            all += cancelled.handle(.cancelRequested(silent: true))
        }
        var deletes = 0
        for effect in all {
            switch effect {
            case .eraseTypedIfOurs(let expect):
                XCTAssertFalse(expect.isEmpty); deletes += 1
            case .replaceTailIfOurs(let expect, let erase, _, _, _):
                XCTAssertFalse(expect.isEmpty)
                XCTAssertLessThanOrEqual(erase, expect.count)   // never erase past what we typed
                deletes += 1
            default: break
            }
        }
        XCTAssertGreaterThan(deletes, 0)   // the corpus actually exercised the delete paths
    }

    // MARK: - Structural invariant (the clipboard)

    /// Keep clipboard access confined to the temporary lease (whose restoration
    /// behavior is tested in ClipboardDeliveryTests) and explicit Hub Copy.
    func testClipboardAccessIsConfinedToDeliveryAndExplicitCopy() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // ParlaCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Sources")
        let walk = try XCTUnwrap(FileManager.default.enumerator(at: sources,
                                                                includingPropertiesForKeys: nil))
        var uses: Set<String> = []
        for case let url as URL in walk where url.pathExtension == "swift" {
            if url.lastPathComponent == "ClipboardDelivery.swift" { continue }
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("NSPasteboard") {
                let owner = lines[...i].last { $0.contains("func ") }?
                    .trimmingCharacters(in: .whitespaces) ?? "top level"
                uses.insert("\(url.lastPathComponent): \(owner) → "
                            + line.trimmingCharacters(in: .whitespaces))
            }
        }
        XCTAssertEqual(uses, [
            "HubModel.swift: static func writeExplicitCopy(_ text: String) { → NSPasteboard.general.clearContents()",
            "HubModel.swift: static func writeExplicitCopy(_ text: String) { → NSPasteboard.general.setString(text, forType: .string)",
        ])
    }
}

extension DictationSessionTests {
    func testOnlyOrdinaryDictationSelectsCloud() {
        var s = Settings(); s.whisperModelPath = "/fake/local.bin"
        s.recognitionEngine = .cloud; s.cloudTranscription.consentedHost = "api.groq.com"
        let preset = TransformPreset(name: "P", instruction: "x")
        XCTAssertEqual(Session(gen: 1, mode: .dictation, settings: s, cleanupConfigured: true).recognition.selection.engine, .cloud)
        for mode: DictationSession.Mode in [.command(selection: "text"), .savedPreset(selection: "text", preset: preset)] {
            let r = Session(gen: 1, mode: mode, settings: s, cleanupConfigured: true).recognition
            XCTAssertEqual(r.selection, RecognitionSelection.whisper(localPath: "/fake/local.bin"), "\(mode)")
        }
    }
}
