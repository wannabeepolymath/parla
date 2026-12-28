import AppKit
import XCTest
import ParlaCore
@testable import Parla

final class HubTransformTests: XCTestCase {
    private var directory: URL!
    private var store: SettingsStore!
    private var hub: HubModel!
    private var history: HistoryStore!

    private final class Client: CleanupProviding {
        var instruction: String?
        var source: String?
        func clean(transcript: String, context: CleanupContext) async throws -> String {
            instruction = transcript; source = context.selection
            return "translated result"
        }
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("parla-hub-transform-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try recordWave4BFixture(directory, "created")
        store = SettingsStore(url: directory.appendingPathComponent("settings.json"), credentials: testCredentialStore())
        history = HistoryStore(url: directory.appendingPathComponent("history.json"))
        var s = Settings(); s.dictionary = ["Keep"]; s.anthropicApiKey = "fake-preserve"
        s.replacements = [.init(source: "cat", replacement: "dog")]
        try store.saveTestSettings(s)
        hub = HubModel(store: store, history: history, recordings: RecordingStore(directory: directory.appendingPathComponent("recordings"))); hub.refresh()
    }

    override func tearDownWithError() throws {
        hub.flushPendingSave(); hub = nil
        HotkeyMonitor.suspended = false
        try FileManager.default.removeItem(at: directory)
        try recordWave4BFixture(directory, "removed")
    }

    func testPolishUsesOnlyItsInstructionAndRechecksSecurityBeforeSending() async throws {
        let preset = TransformPreset(name: "My preset", instruction: "Translate into French")
        XCTAssertTrue(hub.savePreset(preset))
        hub.selectPreset(preset.id)
        let source = " \tPlease proofread teh text.\r\n "
        let m = DictationSession(), client = Client()
        let start = m.handle(DictationCleanupOutput.selectionRequest(settings: hub.settings, configured: true,
            selection: source, target: .init(focus: .editable), polish: true))
        let s = try XCTUnwrap(start.compactMap { if case .runSavedPreset(let s) = $0 { return s }; return nil }.first)
        XCTAssertEqual(try hub.settings.selectedTransformPreset(), preset)
        let instruction = try XCTUnwrap(s.preset?.intent)
        let blocked = await DictationCleanupOutput.selectionTransform(session: s, instruction: instruction, secure: { true }) { _ in client }
        XCTAssertNotNil(blocked?.failure)
        XCTAssertNil(client.source)
        let result = await DictationCleanupOutput.selectionTransform(session: s, instruction: instruction) { _ in client }
        XCTAssertNil(result?.failure)
        XCTAssertEqual(client.source, source)
        XCTAssertEqual(client.instruction, TransformPreset.polish.instruction)
        XCTAssertTrue(instruction.contains("Proofread"))
    }

    func testPolishRefusalsUseShortcutMessages() {
        let m = DictationSession()
        func request(_ text: String, _ focus: Inserter.FocusTarget, configured: Bool = true) -> [DictationSession.Effect] {
            m.handle(DictationCleanupOutput.selectionRequest(settings: hub.settings, configured: configured,
                selection: text, target: .init(focus: focus), polish: true))
        }
        for text in ["", " \t\n "] { XCTAssertEqual(request(text, .editable), [.hud(.error("Select text first"))]) }
        XCTAssertEqual(request("secret", .secure), [.secureRefusal("Not available in password fields")])
        XCTAssertEqual(request("text", .editable, configured: false), [.hud(.error("Turn on and set up cleanup to use presets"))])
        XCTAssertEqual(m.gen, 0)
    }

    func testPolishPreservesBoundariesAndOnlyReplacesChangedVerifiedText() throws {
        let source = " \tHello\r\n "
        for (result, matches) in [("Hello!", true), ("Hello", true), ("Hello!", false), ("Hello", false)] {
            let m = DictationSession()
            let start = m.handle(DictationCleanupOutput.selectionRequest(settings: hub.settings, configured: true,
                selection: source, target: .init(focus: .editable), polish: true))
            let s = try XCTUnwrap(start.compactMap { if case .runSavedPreset(let s) = $0 { return s }; return nil }.first)
            let probe = TransformProbe(focus: .editable, selectionStillMatches: matches, destinationStillMatches: matches)
            let fx = m.handle(.transformReady(s, text: "\n" + result + "  ", probe: probe))
            let expected = " \t" + result + "\r\n "
            let inserts = fx.compactMap { if case .insertText(let t, _, _) = $0 { return t }; return nil }
            XCTAssertEqual(inserts, matches && result != "Hello" ? [expected] : [])
            XCTAssertEqual(fx.contains(.hud(.notice("Already clean"))), matches && result == "Hello")
            let records: [(String?, TransformProvenance.Outcome)] = fx.compactMap {
                if case .appendTransformHistory(_, let text, _, let provenance, _) = $0 { return (text, provenance.outcome) }
                return nil
            }
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.0, expected)
            XCTAssertEqual(records.first?.1, matches ? .completed : .parked)
        }
    }

    func testPolishKeepsHistoryOffAndRefusesOverlongResultsIncludingRestoredSpaces() throws {
        var settings = hub.settings
        settings.historyEnabled = false
        for text in ["same", String(repeating: "x", count: 2000)] {
            let m = DictationSession()
            let start = m.handle(DictationCleanupOutput.selectionRequest(settings: settings, configured: true,
                selection: " same ", target: .init(focus: .editable), polish: true))
            let s = try XCTUnwrap(start.compactMap { if case .runSavedPreset(let s) = $0 { return s }; return nil }.first)
            let probe = TransformProbe(focus: .editable, selectionStillMatches: true, destinationStillMatches: true)
            let fx = m.handle(.transformReady(s, text: text, probe: probe))
            XCTAssertTrue(fx.contains(.hud(text == "same" ? .notice("Already clean") : .error("Transform failed"))))
            XCTAssertFalse(fx.contains { switch $0 { case .insertText, .appendTransformHistory: return true; default: return false } })
        }
    }

    @MainActor func testHistoryRetryExcludesOnlyTheBuiltInPolishPreset() {
        func row(_ preset: TransformPreset) -> HistoryEntry {
            HistoryEntry(raw: "teh", cleaned: "the", operation: .init(origin: .selection, preset: preset, outcome: .completed))
        }
        XCTAssertFalse(HistoryPage.offersRetry(row(.polish)))
        XCTAssertTrue(HistoryPage.offersRetry(row(.init(name: "Polish", instruction: "Fix spelling"))))
        XCTAssertTrue(HistoryPage.offersRetry(HistoryEntry(raw: "dictation")))
    }

    @MainActor func testIdlePillClickRequiresSameControlAndDragNeverPolishes() throws {
        try checkPillGesture(dragFrom: 2, to: 0) // grip across Polish
        try checkPillGesture(dragFrom: 0, to: 1) // Polish across Scratchpad
    }

    @MainActor private func checkPillGesture(dragFrom start: Int, to end: Int) throws {
        let hud = HUD()
        hud.wittyDraws = { false }
        let panel = try XCTUnwrap(Mirror(reflecting: hud).children.first { $0.label == "panel" }?.value as? NSPanel)
        panel.alphaValue = 0
        defer { hud.showAlways = false; hud.hide() }
        let pill = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? DraggablePill }.first)
        var polishes = 0, opens = 0, drops = 0
        hud.onPolish = { polishes += 1 }; hud.onScratchpad = { opens += 1 }
        hud.showAlways = true
        XCTAssertEqual(pill.accessibilityCustomActions()?.first?.name, "Polish selected text")
        pill.onHover?(true)
        XCTAssertEqual(pill.tools.compactMap { $0.accessibilityLabel() }, ["Polish selected text", "Open Scratchpad", "Move"])
        XCTAssertTrue(pill.tools.allSatisfy { $0.image != nil })
        pill.onHover?(false)
        XCTAssertTrue(pill.tools.allSatisfy(\.isHidden))
        pill.onHover?(true)
        let points = pill.tools.map { pill.convert(NSPoint(x: $0.frame.midX, y: $0.frame.midY), to: nil) }
        func mouse(_ type: NSEvent.EventType, _ index: Int) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: points[index], modifierFlags: [], timestamp: 0,
                               windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        pill.mouseDown(with: mouse(.leftMouseDown, 1)); pill.mouseUp(with: mouse(.leftMouseUp, 0))
        XCTAssertEqual(polishes + opens, 0)
        pill.mouseDown(with: mouse(.leftMouseDown, 0)); pill.mouseUp(with: mouse(.leftMouseUp, 0))
        XCTAssertEqual(polishes, 1)
        XCTAssertEqual(opens, 0, "Polish must not call the Scratchpad activation path")
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel)); XCTAssertFalse(panel.isKeyWindow)
        pill.mouseDown(with: mouse(.leftMouseDown, 1)); pill.mouseUp(with: mouse(.leftMouseUp, 1))
        XCTAssertEqual(opens, 1, "Opening Scratchpad intentionally focuses its editor")
        let origin = panel.frame.origin
        pill.onDragEnd = { drops += 1 }
        pill.mouseDown(with: mouse(.leftMouseDown, start)); pill.mouseDragged(with: mouse(.leftMouseDragged, end))
        pill.mouseUp(with: mouse(.leftMouseUp, 0))
        XCTAssertNotEqual(panel.frame.origin, origin)
        XCTAssertEqual(opens, 1); XCTAssertFalse(panel.isKeyWindow)
        XCTAssertEqual(drops, 1); XCTAssertEqual(polishes, 1)
    }

    func testCancelStarterLeavesSavedPresetsAndOutputAlone() throws {
        let existing = TransformPreset(name: "Shorten", instruction: "Make concise")
        XCTAssertTrue(hub.savePreset(existing))
        hub.selectPreset(existing.id)
        hub.settings.outputMode = .selectedPreset
        hub.flushPendingSave()
        let before = hub.settings
        let saved = try Data(contentsOf: store.url)

        for starter in before.availableTransformStarters {
            // Cancel dismisses the editor, discarding its local value without saving.
            var draft = starter.makeDraft()
            draft.name = "Temporary"
            draft.instruction = "Keep only the first sentence."
            draft.localPreserveSourceLanguage = true
            let reopened = starter.makeDraft()
            XCTAssertNotEqual(reopened.id, draft.id)
            XCTAssertEqual(reopened.name, starter.name)
            XCTAssertEqual(reopened.instruction, starter.instruction)
            XCTAssertNil(reopened.localPreserveSourceLanguage)
            XCTAssertEqual(hub.settings, before)
            hub.flushPendingSave()
            XCTAssertEqual(try Data(contentsOf: store.url), saved)
        }
    }

    func testEditSaveReloadAndSelectEachStarter() throws {
        let starters = hub.settings.availableTransformStarters
        XCTAssertEqual(starters.map(\.name), ["Coding prompt", "Roman Hinglish"])
        XCTAssertTrue(hub.settings.transformPresets.isEmpty)
        for starter in starters {
            let previous = hub.settings.selectedPresetID
            let output = hub.settings.outputMode
            var preset = starter.makeDraft()
            XCTAssertEqual(preset.kind, .rewrite)
            preset.instruction += " Keep paragraph breaks."
            XCTAssertTrue(hub.savePreset(preset))
            hub.flushPendingSave()
            hub.refresh()
            XCTAssertEqual(hub.settings.transformPresets.last, preset)
            XCTAssertEqual(hub.settings.selectedPresetID, previous)
            XCTAssertEqual(hub.settings.outputMode, output)
            XCTAssertFalse(hub.settings.availableTransformStarters.contains { $0.name == starter.name })

            hub.selectPreset(preset.id)
            hub.settings.outputMode = .selectedPreset
            hub.flushPendingSave()
            XCTAssertEqual(try store.load().selectedTransformPreset(), preset)
            XCTAssertEqual(store.load().outputMode, .selectedPreset)
        }
        XCTAssertTrue(hub.settings.availableTransformStarters.isEmpty)
    }

    func testStarterVisibilityFollowsSavedNamesAndRenamedCopyCanSave() throws {
        for starter in TransformStarter.all {
            let existing = TransformPreset(name: "  \(starter.name.uppercased())\n", instruction: "Use bullets.")
            XCTAssertTrue(hub.savePreset(existing))
            XCTAssertFalse(hub.settings.availableTransformStarters.contains { $0.name == starter.name })
            var copy = starter.makeDraft()
            XCTAssertFalse(hub.savePreset(copy))
            XCTAssertEqual(hub.presetError, "Another preset has this name.")
            copy.name += " for work"
            XCTAssertTrue(hub.savePreset(copy))
            hub.deletePreset(existing.id)
            hub.flushPendingSave()
            hub.refresh()
            XCTAssertTrue(hub.settings.transformPresets.contains(copy))
            XCTAssertTrue(hub.settings.availableTransformStarters.contains { $0.name == starter.name })
        }
    }

    func testReachablePresetCRUDSelectionRoundtripAndDeletedSelectionMovesOn() throws {
        XCTAssertTrue(HubPage.allCases.contains(.transforms)); XCTAssertTrue(hub.settings.transformPresets.isEmpty)
        let first = TransformPreset(name: "Shorten", instruction: "Make concise")
        let second = TransformPreset(name: "Hindi", kind: .translation, targetLanguage: "Hindi")
        XCTAssertTrue(hub.savePreset(first)); XCTAssertTrue(hub.savePreset(second))
        hub.selectPreset(first.id); hub.settings.outputMode = .selectedPreset
        hub.flushPendingSave(); hub.refresh()
        XCTAssertEqual(store.load().transformPresets, [first, second]); XCTAssertEqual(store.load().selectedPresetID, first.id)
        XCTAssertEqual(store.load().outputMode, .selectedPreset)
        XCTAssertEqual(store.load().dictionary, ["Keep"]); XCTAssertNil(store.load().anthropicApiKey); XCTAssertEqual(testStoredKey(store.credentials, .anthropic), "fake-preserve")
        XCTAssertEqual(store.load().replacements, [.init(source: "cat", replacement: "dog")])
        var edit = first; edit.instruction = "Use bullets"; edit.name = "Bullets"
        XCTAssertTrue(hub.savePreset(edit, replacing: first.id))
        hub.flushPendingSave(); hub.refresh(); XCTAssertEqual(store.load().transformPresets[0], edit)
        hub.deletePreset(first.id); hub.flushPendingSave(); hub.refresh()
        // Deleting the chosen preset moves the choice to one that exists; dictation never points at nothing.
        XCTAssertEqual(store.load().selectedPresetID, second.id); XCTAssertNil(hub.selectedPresetError)
        XCTAssertEqual(store.load().outputMode, .selectedPreset); XCTAssertEqual(store.load().transformPresets, [second])
        XCTAssertFalse(hub.savePreset(edit, replacing: first.id))
        let unselected = TransformPreset(name: "Other", instruction: "Shorter"); XCTAssertTrue(hub.savePreset(unselected))
        hub.deletePreset(unselected.id); hub.flushPendingSave()
        XCTAssertEqual(store.load().selectedPresetID, second.id); XCTAssertEqual(store.load().outputMode, .selectedPreset)
        hub.deletePreset(second.id); hub.flushPendingSave()
        XCTAssertNil(store.load().selectedPresetID); XCTAssertEqual(store.load().outputMode, .cleanup)
        XCTAssertTrue(store.load().transformPresets.isEmpty)
    }

    func testValidationLoadAndSaveGatesPreserveUnownedSettings() throws {
        XCTAssertFalse(hub.savePreset(TransformPreset(name: " ", instruction: "x")))
        XCTAssertFalse(hub.savePreset(TransformPreset(name: "Name", instruction: " ")))
        XCTAssertFalse(hub.savePreset(TransformPreset(name: "Name", kind: .translation, targetLanguage: "")))
        let p = TransformPreset(name: "Name", instruction: "x")
        XCTAssertTrue(hub.savePreset(p)); XCTAssertFalse(hub.savePreset(p))
        hub.selectPreset(p.id); let missing = UUID(); hub.selectPreset(missing)
        XCTAssertEqual(hub.settings.selectedPresetID, p.id); XCTAssertNotNil(hub.presetError)
        hub.flushPendingSave()
        let malformed = Data("{\"dictionary\":[\"Preserve\"],\"outputMode\":\"selectedPreset\",\"selectedPresetID\":\"\(p.id.uuidString)\",\"transformPresets\":[{}]}".utf8)
        try malformed.write(to: store.url); hub.refresh()
        XCTAssertNotNil(hub.loadError); XCTAssertEqual(hub.settings.dictionary, ["Preserve"])
        XCTAssertEqual(hub.settings.selectedPresetID, p.id); XCTAssertEqual(hub.settings.outputMode, .selectedPreset)
        XCTAssertThrowsError(try hub.settings.selectedTransformPreset())
        XCTAssertFalse(hub.savePreset(p)); hub.selectPreset(nil); hub.deletePreset(p.id)
        hub.setOptionalHotkey(\.runSelectedPreset, to: KeyChord(17, [.ctrl, .opt]))
        hub.settings.outputMode = .raw; hub.flushPendingSave()
        XCTAssertEqual(try Data(contentsOf: store.url), malformed)
    }

    func testPresetNameCountsCharactersAndRefusesDuplicateNames() throws {
        XCTAssertTrue(hub.savePreset(TransformPreset(name: String(repeating: "a", count: 120), instruction: "x")))
        XCTAssertTrue(hub.savePreset(TransformPreset(name: String(repeating: "中", count: 41), instruction: "x")))
        XCTAssertFalse(hub.savePreset(TransformPreset(name: String(repeating: "a", count: 121), instruction: "x")))
        let shorten = TransformPreset(name: "Shorten", instruction: "Make concise")
        XCTAssertTrue(hub.savePreset(shorten))
        XCTAssertFalse(hub.savePreset(TransformPreset(name: " shorten ", instruction: "Other")))
        XCTAssertNotNil(hub.presetError)
        XCTAssertTrue(hub.savePreset(TransformPreset(name: "Shorten more", instruction: "Other")))
        var edit = shorten; edit.instruction = "Use bullets"
        XCTAssertTrue(hub.savePreset(edit, replacing: shorten.id))
        edit.name = "Shorten more"
        XCTAssertFalse(hub.savePreset(edit, replacing: shorten.id))
        // Saved duplicates stay editable as long as the name is unchanged.
        hub.flushPendingSave(); var legacy = store.load(); let twin = TransformPreset(name: "Shorten", instruction: "Twin")
        legacy.transformPresets.append(twin); try store.saveTestSettings(legacy); hub.refresh()
        var twinEdit = twin; twinEdit.instruction = "Edited twin"
        XCTAssertTrue(hub.savePreset(twinEdit, replacing: twin.id))
    }

    func testSaveErrorRemainsVisibleAndDoesNotPersistPreset() throws {
        let blocked = directory.appendingPathComponent("blocked")
        try Data("file".utf8).write(to: blocked)
        let badStore = SettingsStore(url: blocked.appendingPathComponent("settings.json"), credentials: testCredentialStore())
        let badHub = HubModel(store: badStore, history: history, recordings: RecordingStore(directory: directory.appendingPathComponent("recordings")))
        XCTAssertTrue(badHub.savePreset(.init(name: "Test", instruction: "Shorten")))
        badHub.flushPendingSave()
        XCTAssertNotNil(badHub.saveError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: badStore.url.path))
    }

    func testHubSaveToPhysicalShortcutToFrozenSelectionRequestWithoutASR() async throws {
        let p = TransformPreset(name: "Hindi", kind: .translation, targetLanguage: "Hindi")
        XCTAssertTrue(hub.savePreset(p)); hub.selectPreset(p.id)
        hub.setOptionalHotkey(\.runSelectedPreset, to: KeyChord(17, [.ctrl, .opt]))
        hub.flushPendingSave(); hub.refresh()
        let encoded = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as! [String: Any]
        XCTAssertEqual((encoded["hotkeys"] as? [String: Any])?["runSelectedPreset"] as? String, "ctrl+opt+t")
        let monitor = HotkeyMonitor(store: store), machine = DictationSession(), client = Client()
        var pending: DictationSession.Session?
        var effects: [DictationSession.Effect] = []
        monitor.onEdge = { [self] edge in
            guard edge == .runSelectedPreset else { return }
            effects = machine.handle(.startSavedPreset(settings: store.load(), cleanupConfigured: true, selection: "original source",
                target: .init(focus: .editable, bundleID: "destination", appName: "Editor")))
            pending = effects.compactMap { if case .runSavedPreset(let s) = $0 { return s }; return nil }.first
        }
        XCTAssertTrue(monitor.receiveKeyDown(keyCode: 17, modifiers: [.ctrl, .opt], at: 1))
        let operation = try XCTUnwrap(pending)
        XCTAssertFalse(effects.contains(.ensureModelLoaded))
        XCTAssertFalse(effects.contains { if case .transcribeCommand = $0 { return true }; if case .applyPreferencesAndStartCapture = $0 { return true }; return false })
        hub.deletePreset(p.id); hub.flushPendingSave() // queued operation keeps its snapshot
        let text = try await operation.transform(instruction: operation.preset!.intent) { _ in client }
        XCTAssertEqual(client.source, "original source"); XCTAssertTrue(client.instruction!.contains("Hindi"))
        let done = machine.handle(.transformReady(operation, text: text, probe: .capture(for: operation, currentGeneration: machine.gen,
            focus: { .editable }, destinationStillMatches: { true }, selectedText: { "original source" })))
        for effect in done {
            if case let .appendTransformHistory(raw, cleaned, appName, provenance, metrics) = effect {
                history.append(.init(raw: raw, cleaned: cleaned, appName: appName, metrics: metrics, operation: provenance))
            }
        }
        let row = try XCTUnwrap(HistoryStore(url: history.url).entries.first)
        XCTAssertEqual(row.raw, "original source"); XCTAssertEqual(row.cleaned, "translated result")
        XCTAssertEqual(row.operation?.presetID, p.id); XCTAssertEqual(row.operation?.origin, .selection)
        XCTAssertTrue(done.contains(.insertText("translated result", historyEnabled: true)))
    }

    func testOptionalShortcutNilCollisionsReservedTriggerClearRepeatAndSuspension() {
        let chord = KeyChord(17, [.ctrl, .opt])
        XCTAssertNil(store.load().hotkeys.runSelectedPreset)
        for invalid in [hub.settings.hotkeys.pasteLast, hub.settings.hotkeys.openScratchpad,
                        hub.settings.hotkeys.handsFree, KeyChord(53, .cmd), KeyChord(17), KeyChord(17, .fn), KeyChord(55)] {
            hub.setOptionalHotkey(\.runSelectedPreset, to: invalid)
            XCTAssertNotNil(hub.hotkeyError); XCTAssertNil(hub.settings.hotkeys.runSelectedPreset)
        }
        hub.setOptionalHotkey(\.runSelectedPreset, to: chord); hub.flushPendingSave()
        let monitor = HotkeyMonitor(store: store); var edges: [HotkeyMonitor.Edge] = []
        monitor.onEdge = { edges.append($0) }
        XCTAssertTrue(monitor.receiveKeyDown(keyCode: 17, modifiers: [.ctrl, .opt], at: 1))
        XCTAssertTrue(monitor.receiveKeyDown(keyCode: 17, modifiers: [.ctrl, .opt], isRepeat: true, at: 2))
        XCTAssertEqual(edges, [.runSelectedPreset])
        HotkeyMonitor.suspended = true
        XCTAssertFalse(monitor.receiveKeyDown(keyCode: 17, modifiers: [.ctrl, .opt], at: 3))
        XCTAssertEqual(edges, [.runSelectedPreset]); HotkeyMonitor.suspended = false
        monitor.handle(keyCode: 63, modifiers: .fn, at: 4)
        XCTAssertFalse(monitor.receiveKeyDown(keyCode: 17, modifiers: [.ctrl, .opt], at: 5))
        XCTAssertEqual(edges, [.runSelectedPreset, .down(command: false), .cancel])
        hub.setOptionalHotkey(\.runSelectedPreset, to: nil); hub.flushPendingSave()
        XCTAssertFalse(monitor.receiveKeyDown(keyCode: 17, modifiers: [.ctrl, .opt], at: 6))
        XCTAssertNil(store.load().hotkeys.runSelectedPreset)
        XCTAssertFalse(monitor.receiveKeyDown(keyCode: 17, modifiers: [.ctrl, .opt], isRepeat: true, at: 7))
    }

    func testVocabularyTransferExcludesModesPresetsAndHotkey() throws {
        let p = TransformPreset(name: "Private preset", instruction: "Private instruction")
        XCTAssertTrue(hub.savePreset(p)); hub.selectPreset(p.id); hub.settings.outputMode = .raw
        hub.setOptionalHotkey(\.runSelectedPreset, to: KeyChord(17, [.ctrl, .opt])); hub.flushPendingSave()
        let data = try VocabularyDocument(settings: store.load()).encoded()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("Private")); XCTAssertFalse(text.contains("outputMode")); XCTAssertFalse(text.contains("runSelectedPreset"))
        var imported = Settings(); imported.dictionary = ["Imported"]
        hub.previewVocabulary(try VocabularyDocument(settings: imported).encoded()); hub.applyVocabulary(.merge)
        XCTAssertEqual(store.load().transformPresets, [p]); XCTAssertEqual(store.load().outputMode, .raw)
        XCTAssertEqual(store.load().selectedPresetID, p.id); XCTAssertNotNil(store.load().hotkeys.runSelectedPreset)
    }
}
