import AppKit
import AVFoundation
import Combine
import ParlaCore
import os

final class AppDelegate: NSObject, NSApplicationDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let store = SettingsStore()
    let templates = GuidedTemplateOwner()
    let audioImport = AudioImportOwner()
    let savedImports = SavedAudioImportOwner(root: SavedAudioImportOwner.defaultRoot)
    let meetingHub = MainActor.assumeIsolated { MeetingHubController() }
    private var meetingIndicatorObserver: AnyCancellable?
    lazy var noteControls: NoteControls = MainActor.assumeIsolated {
        let controls = NoteControls(store: store, port: .live(meetingHub))
        controls.bind(meetingHub)
        controls.acknowledge = { reply in
            NSApp.activate(ignoringOtherApps: true) // accessory app: the alert would open behind
            let alert = NSAlert()
            alert.messageText = "Everyone in this meeting knows it's being recorded"
            alert.addButton(withTitle: "Record"); alert.addButton(withTitle: "Cancel")
            reply(alert.runModal() == .alertFirstButtonReturn)
        }
        controls.show = { [weak self] in self?.hud.show($0) }
        controls.hide = { [weak self] in self?.hud.hide() }
        return controls
    }
    private var meetingRecording = false
    private var meetingAppleObserver: AnyCancellable?, meetingParakeetObserver: AnyCancellable?
    override init() {
        super.init()
        configureGuidedTemplates()
        MainActor.assumeIsolated { configureMeetingHub() }
        audioImport.savedImports = savedImports
        audioImport.observeLockAndSleep(also: { [weak self] in self?.templates.cancel("Form canceled because your Mac locked or went to sleep.") })
        savedImports.enqueue = { [weak self] job, done in
            guard let self else { job.revoke(); job.operation.finish(); done(.failure(CancellationError())); return nil }
            let request = job.authority.configuration.request
            return MainActor.assumeIsolated {
                let next = SavedAudioImportExecution.enqueue(previous:self.processTask,admission:self.localCleanupAdmission,store:self.savedImports.store,
                    job:job,settings:self.store,enter:{ [weak self] in
                        guard let self else { throw CancellationError() }
                        try await MainActor.run {
                            if request.selection.engine == .appleSpeech { self.appleSpeechPreparation.deliberateEntry() }
                            try ParakeetAudioEntry.recovery(request,owner:self.parakeetPreparation)
                        }
                    },load:{ [weak self] request in
                        guard let self else { throw CancellationError() }
                        let (resident, factory) = await MainActor.run { (self.residentRecognition, self.recognitionFactory(for: request)) }
                        return try await RecognitionAcquisition.acquire(request:request,resident:resident,factory:factory,operation:job.operation,
                            selectionEpoch:job.authority.selectionEpoch,preparationEpoch:job.authority.preparationEpoch)
                    },done:done)
                if let next { self.processTask = next }
                return next
            }
        }
    }

    /// The callable production binder receives all authority as inert closures.
    /// Production capture is ON: `captureCapability: true`, with microphone and
    /// selected-application capture enabled.
    @MainActor private func configureMeetingHub() {
        meetingHub.discoverApplications = {
            NSWorkspace.shared.runningApplications.compactMap { app in
                guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,!app.isTerminated,
                      let bundle = app.bundleIdentifier,let path = app.bundleURL?.path,let executable = app.executableURL?.path,
                      let launched = app.launchDate,let stamp = try? MeetingSession.nanoseconds(seconds:launched.timeIntervalSince1970),
                      let label = app.localizedName else { return nil }
                return MeetingHubController.ApplicationSnapshot(selectionID:UUID(),revision:UUID(),pid:app.processIdentifier,
                    launchNanoseconds:stamp,bundleID:bundle,bundlePath:path,executablePath:executable,label:label)
            }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }
        meetingHub.openApplicationPrivacy = {
            if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") { NSWorkspace.shared.open(url) }
        }
        let wall = { try MeetingSession.nanoseconds(seconds:Date().timeIntervalSince1970) }
        let parla = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Parla",isDirectory:true)
        meetingHub.bind(.init(captureCapability:true,makeStore:{ root in
            MeetingSessionStore(root:root,profile:.init(),bottom:MeetingDarwinBottom(uptime:{ProcessInfo.processInfo.systemUptime},checkpoint:{_,_ in}),wallClock:wall)
        },libraryRoot:parla,legacyRoot:parla.appendingPathComponent("meeting-session",isDirectory:true),microphone:{[recorder] input in MeetingMicrophoneCapture(recorder:recorder,input:input,enabled:true).port },
        resolveInput:{[recorder] in try recorder.resolveMeetingInput(requestedUID:$0)},authorization:{
            switch AVCaptureDevice.authorizationStatus(for:.audio) { case .authorized:return .authorized; case .notDetermined:return .undetermined; default:return .denied }
        },requestAccess:{ AVCaptureDevice.requestAccess(for:.audio,completionHandler:$0) },openPrivacy:{
            if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(url) }
        },settings:{[store] in try store.savedRetrySnapshot()},settingsObject:store,selectionEpoch:{[unowned self] in self.preparationSelectionEpoch },
        enqueue:{[weak self] job in
            guard let self else { job.revoke(); job.operation.finish(); return nil }
            let request = job.context.configuration.request
            let next = MeetingRecognitionExecution.enqueue(previous:self.processTask,admission:self.localCleanupAdmission,job:job,settings:self.store,enter:{[weak self] in
                    guard let self else { throw CancellationError() }
                    try await MainActor.run {
                        guard job.context.current else { throw CancellationError() }
                        if request.selection.engine == .appleSpeech { self.appleSpeechPreparation.deliberateEntry() }
                        try ParakeetAudioEntry.recovery(request,owner:self.parakeetPreparation)
                    }
                },load:{[weak self] request in
                    guard let self else { throw CancellationError() }
                    let (resident,factory) = try await MainActor.run { () throws -> (RecognitionResident?,RecognitionFactory) in
                        guard job.context.current else { throw CancellationError() }; return (self.residentRecognition,self.recognitionFactory(for:request))
                    }
                    return try await RecognitionAcquisition.acquire(request:request,resident:resident,factory:factory,operation:job.operation,
                        selectionEpoch:job.context.selectionEpoch,preparationEpoch:job.context.preparationEpoch)
                })
            if let next { self.processTask = next }; return next
        },diagnostics:.shared,security:{ OriginalCopyController.currentSecurity() == .safe },copy:HubModel.writeExplicitCopy,wall:wall,applicationCapability:.production,application:{ [weak hub = meetingHub] attempt in
            // The native listener's source-ended signal (app quit or route change) is the only source-loss evidence.
            let core = MeetingApplicationAudioCapture()
            core.onSourceEnded = { hub?.applicationSourceInvalidated(attempt.consent) }
            return .injected(MeetingSelectedApplicationCapture(binding:attempt.binding,core:.live(core),enabled:true).port)
        }))
        _ = noteControls // subscribes to the controller's note events
        hud.onNoteStop = { [weak self] in MainActor.assumeIsolated { self?.noteControls.stop() } }
        // Lane 07: the Notes page records and stops through the same controls as the pill and menu bar.
        meetingHub.noteRecordAction = { [weak self] in MainActor.assumeIsolated { self?.noteControls.toggle() } }
        meetingHub.noteStopAction = { [weak self] in MainActor.assumeIsolated { self?.noteControls.stop() } }
        hud.onNoteOpen = { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.meetingHub.requestedNote = self.noteControls.lastSaved }
            self.templates.cancel("Form canceled."); self.hubModel.requestedPage = .notes; self.hubController.show()
        }
        meetingIndicatorObserver = meetingHub.$model.sink { [weak self] model in
            guard let self else { return }
            let active = model.stoppingAvailable
            guard active != self.meetingRecording else { return }
            self.meetingRecording = active
            if active { self.hud.clearSpelling() }
            DispatchQueue.main.async { MainActor.assumeIsolated { WittyLink.shared.readinessChanged() } } // $model sinks run before the new value lands
            if active { self.showMeetingIndicator() } else { self.showIdle() }
        }
        meetingHub.maintainSavedMeeting()
    }
    /// Resource-free owner is created eagerly; all execution uses this app's existing owners.
    private func configureGuidedTemplates() {
        templates.bind(store: store, capture: RecorderGuidedTemplateCapture(recorder: recorder), admission: recorder.admission,
                       local: MainActor.assumeIsolated { localCleanupAdmission })
        templates.permission = { [weak self] in self?.micGranted == true }
        templates.draftReady = { [weak self] in self?.hubBootstrap.existingHub?.templateDraftReady() == true }
        templates.allowed = { [weak self] in
            guard let self else { return false }
            return !self.updater.committing && !self.session.isCapturing && self.session.pendingOperation == nil
                && self.recorderGeneration == 0 && self.activeMicrophoneTest?.ownsSession != true
                && self.hubBootstrap.existingHub?.recoveryPlayback.id == nil
                && MainActor.assumeIsolated { !self.invocation.tryoutActive }
        }
        templates.selectionEpoch = { [weak self] in self?.preparationSelectionEpoch ?? UUID() }
        templates.preparationEpoch = { [weak self] in
            guard let self else { return nil }
            let engine = self.templates.frozenEngine ?? (try? self.store.savedRetrySnapshot().recognitionEngine)
            if engine == .appleSpeech { return MainActor.assumeIsolated { self.appleSpeechPreparation.snapshot.token } }
            if engine == .parakeet { return MainActor.assumeIsolated { self.parakeetPreparation.snapshot.token } }
            return self.nativePreparation.core.admissionEpoch
        }
        templates.preparationRefusal = { [weak self] request in
            guard let self else { return "Parla is stopping." }
            if request.selection.engine == .parakeet { return MainActor.assumeIsolated { self.parakeetPreparation.cachedRefusal(for: request)?.message } }
            if request.selection.engine == .appleSpeech { return MainActor.assumeIsolated { self.appleSpeechPreparation.cachedRefusal(for: request, deliberate: true)?.message } }
            return self.nativePreparation.cachedRefusal(for: request)?.description
        }
        templates.operationPreparationRefusal = { [weak self] request, operation, selection, preparation in
            guard let self else { return "Parla is stopping." }
            guard request.selection.engine == .whisper else { return self.templates.preparationRefusal(request) }
            return self.nativePreparation.core.cachedRefusal(for: request.selection, operation: operation,
                selectionEpoch: selection, preparationEpoch: preparation)?.description
        }
        templates.discardedPreparationAuthority = { [weak self] request, operation, selection, preparation in
            guard let self else { return "Parla is stopping." }
            guard request.selection.engine == .whisper else { return self.templates.preparationRefusal(request) }
            return self.nativePreparation.core.cachedFormAuthority(for: request.selection, discarding: operation,
                selectionEpoch: selection, preparationEpoch: preparation)?.description
        }
        templates.invalidatePriorAuthority = { [weak self] in
            guard let self else { return }
            self.canceledCaptureUndo.invalidate(); self.clearDictationRecovery(); self.physicalInput.invalidateQueuedMouseStarts()
            MainActor.assumeIsolated { self.invocation.clearResult() }
        }
        templates.invalidateQueuedStarts = { [weak self] in self?.physicalInput.invalidateQueuedMouseStarts() }
        templates.enqueue = { [weak self] operation, work, finished in
            guard let self else { operation.revoke(); operation.finish(); Task { await finished() }; return }
            self.processTask = PendingOperationQueue.enqueue(previous: self.processTask, operation: operation, completes: true, work: work, finished: finished)
        }
        templates.factory = { [weak self] request in self?.recognitionFactory(for: request) ?? RecognitionFactory() }
        templates.resident = { [weak self] in self?.residentRecognition }
        recorder.onGuidedEnd = { [weak self] session, capture, _ in
            DispatchQueue.main.async { self?.templates.captureEnded(session: session, capture: capture) }
        }
    }
    static func cleanupFailoverIntent(_ store: SettingsStore) { store.revokeCleanupFailover(); store.revokeSurroundingTextContext() }

    static func guidedQuitIntent(_ templates: GuidedTemplateOwner, imports: AudioImportOwner) {
        templates.cancel("Form canceled."); imports.invalidate("Import canceled.")
    }

    lazy var history = HistoryStore(settings: store)
    lazy var historySink = HistoryPersistenceSink(history: history, settings: store)
    lazy var originalCopy = OriginalCopyController(configuration: { [weak self] in
        guard let self else { return nil }
        let value = self.store.load(); return self.store.lastError == nil ? value : nil
    }, generation: { [weak self] in self?.session.gen ?? -1 },
       security: OriginalCopyController.currentSecurity, copy: HubModel.writeExplicitCopy)
    lazy var canceledCaptureUndo: CanceledCaptureUndoController = {
        let controller = CanceledCaptureUndoController(configuration: { [weak self] in
            guard let self, !self.canceledCaptureConfigurationInvalid else { return nil }
            let settings = self.store.load(); return self.store.lastError == nil ? settings : nil
        }, generation: { [weak self] in self?.session.gen ?? -1 },
           security: OriginalCopyController.currentSecurity, copy: HubModel.writeExplicitCopy)
        controller.render = { [weak self] in self?.hud.showCanceledCapture($0) }
        controller.enqueue = { [weak self] job in
            guard let self else { job.operation.revoke(); job.releaseAudio(); return }
            self.processTask = self.executionDispatcher.enqueue(.canceledCaptureUndo(job), previous: self.processTask)
        }
        hud.canceledCaptureActions = CanceledCaptureHUDActions(controller)
        hud.onCanceledCaptureDismiss = { [weak controller] in controller?.invalidate() }
        return controller
    }()
    var canceledCaptureConfigurationInvalid = false
    var canceledCaptureDeadlines: [UUID: TimeInterval] = [:]
    lazy var canceledCaptureExecutor = CanceledCaptureCancellationExecutor(controller: canceledCaptureUndo,
        ownedGeneration: { [weak self] in self?.recorderGeneration ?? 0 }, transfer: { [weak self] operation, retain in
            guard let self else { return nil }
            // Clear only this generation's ordinary handoff; Undo never enters it.
            if self.capturedGeneration == self.recorderGeneration {
                self.captured = []; self.capturedGeneration = nil
            }
            // Clear native mirror before stop callbacks can reenter with a new capture.
            self.recorderGeneration = 0
            var transferred: [Float]?
            _ = self.captureDiagnostics.stop(discard: true) {
                transferred = self.recorder.stopCanceledCapture(operationID: operation, retain: retain)
                return []
            }
            return transferred
        })
    lazy var executionDispatcher = DictationExecutionDispatcher(makePreview: { [unowned self] in CanceledCaptureRecognition(controller: self.canceledCaptureUndo,
        typedResident: { [weak self] in
            guard let self else { return nil }
            return await MainActor.run { self.residentRecognition }
        }, factory: self.recognitionFactory, preparationRefused: { [weak self] in self?.nativePreparation.notice($0) }) },
        ordinary: { [weak self] session, samples, ledger in await self?.finish(session, samples: samples, ledger: ledger) })
    lazy var screenVocabulary = ScreenVocabulary(port: .live)
    lazy var guardedEdits = GuardedDictationController(edits: GuardedDictationEdits(
        read: Inserter.dictationField, write: Inserter.writeDictationField))
    lazy var originalCopyMenu: OriginalCopyMenuActions = {
        let actions = OriginalCopyMenuActions(controller: originalCopy)
        actions.edit = { [weak self] action, token in
            // Menu dismissal may precede the target app's focus handoff.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self else { return }
                CorrectionWatcher.shared.disarm()
                switch self.guardedEdits.perform(action, token: token) {
                case .replaced: self.hud.show(.notice(action == .undo ? "Last dictation undone" : "Original text restored"))
                case .refused: self.hud.show(.notice(GuardedDictationEdits<Inserter.FieldIdentity>.refusalMessage))
                case .unverified: self.hud.show(.notice("Couldn’t check the edit — use Copy original text"))
                }
            }
        }
        return actions
    }()
    func clearDictationRecovery() { originalCopy.clear(); guardedEdits.clear(); hud.clearActionNotice() }
    lazy var insertionExecutor: DictationInsertionExecutor = {
        let configuration: () -> Settings? = { [weak self] in
            guard let self else { return nil }
            let value = self.store.load(); return self.store.lastError == nil ? value : nil
        }
        let executor = DictationInsertionExecutor(originals: originalCopy,
            post: DictationInsertionExecutor.configuredPoster(configuration: configuration),
            preparedPost: DictationInsertionExecutor.configuredPreparedPoster(configuration: configuration),
            edits: guardedEdits,
            didPost: { [weak self] text in
                guard let self else { return }
                CorrectionWatcher.shared.arm(inserted: text, dictionary: self.store.load().dictionary)
            })
        executor.disarmLearning = { CorrectionWatcher.shared.disarm() }
        executor.isCurrentOriginal = { [weak self] in self?.session.gen == $0.generation }
        executor.beforeStoredInsertion = { [weak self] in self?.canceledCaptureUndo.invalidate() }
        return executor
    }()
    let physicalInput = PhysicalInputAuthority()
    lazy var hotkey = HotkeyMonitor(store: store, inputAuthority: physicalInput, captureAdmission: recorder.admission)
    let hubBootstrap = HubBootstrapState()
    private var shortcutMenuObserver: AnyCancellable?
    var recordings = RecordingStore.shared
    let recorder = AudioRecorder()
    let hud = HUD()
    /// The dictation flow itself. Every fn edge and every leg completion becomes
    /// an Event; the [Effect] it returns is what Dictation.swift executes. It
    /// owns what used to be a handful of correlated fields here — the generation
    /// counter, the per-dictation latch (settings, focus, command selection) and
    /// the live-typed ledger — so nothing can drift out of step with anything else.
    let session = DictationSession()
    lazy var captureDiagnostics = CaptureDiagnosticCoordinator(snapshot: { [recorder] in recorder.diagnosticSnapshot(for: $0) })
    /// Which generation holds the mic, mirrored out of `session` on main before
    /// every effect (see `send`). 0 = nobody; generations count from 1.
    ///
    /// The machine's own `state` is an enum carrying a `Session`, which carries
    /// `Settings` — Swift arrays and dictionaries. Reading that concurrently with
    /// a main-thread write is a real data race, so the off-main readers (the
    /// streaming loop, whisper's shouldAbort callbacks, the recorder's onEnd tap
    /// thread) read this Int under a lock instead.
    let capturingGen = OSAllocatedUnfairLock(initialState: 0)
    var preparationSelectionEpoch = UUID()
    lazy var nativePreparation: NativePreparation = {
        let owner = NativePreparation.application()
        owner.core.changed = { [weak owner] in DispatchQueue.main.async { owner?.refresh() } }
        owner.configure(store.load(), epoch: preparationSelectionEpoch)
        if store.lastError != nil { owner.revokeDraft() }
        owner.onChange = { [weak self, weak owner] snapshot in
            self?.hubBootstrap.existingHub?.preparationSnapshot = snapshot
            self?.audioImport.preparationChanged(owner?.core.admissionEpoch)
            self?.templates.preparationChanged()
            MainActor.assumeIsolated { self?.meetingHub.whisperPreparationChanged(owner?.core.admissionEpoch) }
            MainActor.assumeIsolated { self?.activePreviewCapture?.preparationChanged(owner?.core.admissionEpoch) }
            onMainActor { WittyLink.shared.readinessChanged() }
        }
        owner.factory = { [weak self] in self?.recognitionFactory ?? RecognitionFactory() }
        owner.resident = { [weak self] in
            guard let self else { return nil }; return await MainActor.run { self.residentRecognition }
        }
        owner.publishResident = { [weak self] handle in
            guard let self else { return }; await MainActor.run { self.publishPrepared(handle) }
        }
        owner.enqueue = { [weak self] operation, work in
            guard let self else { operation.revoke(); return }
            self.processTask = PendingOperationQueue.enqueue(previous: self.processTask, operation: operation, completes: true,
                work: work, finished: { [weak owner] in
                    guard let owner else { return }; await MainActor.run { owner.refresh() }
                })
        }
        return owner
    }()
    lazy var appleSpeechPreparation = MainActor.assumeIsolated { () -> AppleSpeechPreparation in
        let owner = AppleSpeechPreparation.application()
        owner.retireHandles = { [weak self] in
            await self?.retireRecognitionHandles(engine: .appleSpeech)
        }
        owner.enqueue = { [weak self] operation, work, finished in
            guard let self else { operation.revoke(); return }
            self.processTask = PendingOperationQueue.enqueue(previous: self.processTask, operation: operation, completes: true, work: work, finished: finished)
        }
        meetingAppleObserver = owner.$snapshot.sink { [weak self] emitted in self?.meetingHub.applePreparationChanged(emitted); DispatchQueue.main.async { MainActor.assumeIsolated { WittyLink.shared.readinessChanged() } } }
        return owner
    }
    lazy var parakeetPreparation = MainActor.assumeIsolated { () -> ParakeetPreparation in
        let owner = ParakeetPreparation.application()
        owner.enqueue = { [weak self] operation, work, finished in
            guard let self else { operation.revoke(); return }
            self.processTask = PendingOperationQueue.enqueue(previous: self.processTask, operation: operation, completes: true, work: work, finished: finished)
        }
        owner.retireHandles = { [weak self] in
            await self?.retireRecognitionHandles(engine: .parakeet)
        }
        meetingParakeetObserver = owner.$snapshot.sink { [weak self] emitted in self?.meetingHub.parakeetPreparationChanged(emitted); DispatchQueue.main.async { MainActor.assumeIsolated { WittyLink.shared.readinessChanged() } } }
        return owner
    }
    lazy var recognitionFactory: RecognitionFactory = {
        var factory = RecognitionFactory(appleInstalledUse: { [weak self] locale, operation in
        guard let self else { throw AppleSpeechRefusal.closed }
        return try await self.appleSpeechPreparation.installedUse(locale, operation: operation)
    }, preparation: nativePreparation.core, preparationPermission: { [weak self] in
        guard let self else { return false }
        let settings = self.store.load()
        return self.store.lastError == nil && self.nativePreparation.core.matchesSavedPermission(settings)
        }, languageHints: WhisperLanguageHints(),
        // Shared by both delivery modes: the same focusTarget() evidence the landing check uses.
        mayUpload: { await MainActor.run { !AppDelegate.automationSecureEvidence() } })
        MainActor.assumeIsolated { parakeetPreparation.bindFactory(&factory) }
        return factory
    }()
    func recognitionFactory(for request: RecognitionRequest) -> RecognitionFactory {
        if request.selection.engine == .parakeet {
            return MainActor.assumeIsolated { ParakeetAudioEntry.factory(owner: parakeetPreparation) }
        }
        return recognitionFactory
    }
    lazy var nativePreparationMenu = NativePreparationMenuActions { [weak self] action, token in
        self?.templates.cancel("Form canceled."); self?.audioImport.invalidate("Speech settings changed. Choose the file again.")
        MainActor.assumeIsolated { self?.meetingHub.revokePreparation(.whisper) }
        self?.nativePreparation.act(action, token: token)
    }
    var residentRecognition: RecognitionResident?
    var processTask: Task<Void, Never>?
    var operationAudio: [UUID: RecordingStore.CaptureDisposal] = [:] // main only; pruned at actual exit
    // Accessed only on processTask. Removed at finalization or queued cancellation.
    var recognitionHandles: [Int: RecognitionHandle] = [:]
    var recognitionErrors: [Int: String] = [:]
    // Helper retains policy/ports only; native owners are local to its queued run.
    var previewCaptures: [Int: RecognitionPreviewCapture] = [:] // processTask only
    var activePreviewCapture: RecognitionPreviewCapture? // main only
    @MainActor func revokeActivityShadow() { session.revokeActivityShadow() }
    @MainActor func revokeRecognitionPreview() { activePreviewCapture?.revoke() }
    @MainActor func retireRecognitionHandles(engine: RecognitionEngine) async {
        let operation = PendingOperation(name: "Recognition handle retirement")
        let retirement = PendingOperationQueue.enqueue(previous: processTask, operation: operation, completes: true, work: { [weak self] in
            guard let self else { return }
            self.recognitionHandles = self.recognitionHandles.filter { $0.value.request.selection.engine != engine }
        })
        processTask = retirement; await retirement.value
    }
    var activeMicrophoneTest: MicrophoneTestController?
    var tryoutRecognition: RecognitionRequest?
    var tryoutOperation: PendingOperation?
    var recorderGeneration = 0 // main-only native capture owner, also after reducer cancel

    /// Live in-field typing is hard-disabled: keystrokes posted while the user
    /// physically holds fn merge with the modifier (fn+A opens the Dock, ⇧←
    /// becomes select-to-Home) — revisions stall on the first wrong hypothesis
    /// and the finalize demotes to history-only. Shadow streaming keeps the speed
    /// win; the transcript lands as ONE insert at fn-up, after the modifier is
    /// released. Re-enable only with a verified fix for the fn-merge.
    let liveTyping = false

    // Hand-offs from an effect to the async leg that consumes it — the same
    // three values the old inline flow passed from hand to hand.
    var capturedGeneration: Int?
    var captured: [Float] = []                   // .stopCapture(discard: false)
    var capturedSummary: AudioRecorder.CaptureSummary? // set with `captured`, main only
    var captureSummaries: [Int: AudioRecorder.CaptureSummary] = [:] // main only, per ordinary finish
    var pendingPolish: (DictationSession.Session, DictationSession.Landed)?  // .polish
    var selectionDestinations: [Int: Inserter.Destination] = [:] // main only; token captured before async work
    var pendingInstruction: String?              // .transform
    var insertionFailure: String?
    /// Consecutive identical cleanup fallbacks; a success (.done) clears it.
    var cleanupFailures: (reason: String, count: Int)?
    /// Confirmed-prefix window for long dictations: written by stream(), consumed
    /// by the finish() queued right after it — the processTask chain serializes.
    var windowGeneration: Int?
    var window: StreamWindow?

    // Model download-in-progress state (feature 4): non-nil task means a
    // download is running and a second one is refused.
    lazy var catalogDownloads = MainActor.assumeIsolated { CatalogDownloadOwner(root: ModelCatalog.directory.appendingPathComponent("downloads")) }
    // Idle model-unload. `transcriber` is the *resident* context, which the
    // watcher may free; `modelReady` is "a model file loaded successfully at
    // least once" and survives an unload — every health check reads that one,
    // so an unloaded model doesn't put ⚠️ in the menu bar.
    var modelReady = false
    /// The model path that last loaded successfully. A key press retries a
    /// failed load only for this one — a model that has never loaded (missing,
    /// damaged, a broken file of the user's own) would otherwise be re-read, or
    /// re-hashed, on the main thread at every press.
    var lastGoodModelPath: String?
    var lastModelUse = Date()
    var unloadTimer: Timer?
    // Menu-bar spin while recording: the logo's pills turn round a ball, faster as you speak.
    var spinTimer: Timer?
    var spinTarget: Float = 0 // latest mic level, 0–1
    var spinLevel = 0.0, spinSpeed = 0.12, spinAngle = 0.0
    let unloadPolicy = ModelUnloadPolicy.default
    // Discovery, the menu's update line and the install transaction.
    let experimentalRetryOwner = ExperimentalHistoryRetryOwner()
    lazy var localCleanupAdmission = MainActor.assumeIsolated { LocalCleanupAdmission() }
    lazy var importRestartReservation = MainActor.assumeIsolated { ImportRestartReservation() }
    lazy var updater: UpdateController = UpdateController(hud: hud, claimRestart: { [weak self] in
        await self?.claimRestartIfSafe() ?? false
    }, releaseRestart: { [weak self] in
        MainActor.assumeIsolated {
            self?.importRestartReservation.release()
        }
    })

    lazy var automationResults = MainActor.assumeIsolated { AutomationRuntime.shared.results }
    lazy var automationBroker = MainActor.assumeIsolated { AutomationRuntime.shared.broker }
    lazy var invocation: DictationInvocationHost = MainActor.assumeIsolated { DictationInvocationHost(machine: session, inputAuthority: physicalInput, captureAdmission: recorder.admission, broker: automationBroker, results: automationResults,
        settings: { [weak self] in
            guard let self else { return nil }
            let value = self.store.load(); return self.store.lastError == nil ? value : nil
        }, captureCleanupGrant: { [weak self] settings, origin in
            self?.store.captureCleanupFailoverGrant(settings: settings, origin: origin)
        }, configured: { [weak self] settings in
            guard let self else { return false }
            return cleanupIsConfigured(settings: settings, env: ProcessInfo.processInfo.environment, credentials: self.store.credentials)
        }, capabilities: { [weak self] request in
            guard let self, !self.updater.committing else { return .unavailable }
            return ParakeetAudioEntry.capabilities(request, owner: self.parakeetPreparation,
                microphone: { self.micGranted }, otherEngine: {
            guard request.selection.engine == .whisper || request.selection.engine == .appleSpeech else { return .modelUnavailable }
            guard self.nativePreparation.cachedRefusal(for: request) == nil else { return .modelUnavailable }
            guard MainActor.assumeIsolated({ self.appleSpeechPreparation.cachedRefusal(for: request, deliberate: true) }) == nil else { return .modelUnavailable }
            if request.selection.engine == .appleSpeech { return self.micGranted ? nil : .microphoneUnavailable }
            guard self.micGranted else { return .microphoneUnavailable }
            let url = URL(fileURLWithPath: request.modelPath)
            // Cached installed verification only. No hash/download/model construction here.
            guard FileManager.default.fileExists(atPath: request.modelPath),
                  url.deletingLastPathComponent().standardizedFileURL == ModelCatalog.directory.standardizedFileURL,
                  ModelCatalog.model(atPath: request.modelPath) != nil,
                  VerifiedCache().isVerified(url) else { return .modelUnavailable }
            return nil
            })
        }, secure: { [weak self] in
            let secure = Self.automationSecureEvidence()
            if secure { self?.templates.cancel("Form canceled because a password field was active."); self?.audioImport.invalidate("Import canceled because a password field was active.") }
            return secure
        },
        keyboardAllowed: { [weak self] in self.map { !$0.updater.committing && $0.axGranted } ?? false },
        automationAllowed: { [weak self] in self?.store.load().automationEnabled == true },
        explicitEntry: { [weak self] in self?.appleSpeechPreparation.deliberateEntry(); self?.startup.enterDictation() },
        send: { [weak self] in self?.send($0) },
        deliberateASREntry: { [weak self] request in
            guard let self else { return }; ParakeetAudioEntry.deliberate(request, owner: self.parakeetPreparation)
        },
        invalidateOriginal: { [weak self] in self?.clearDictationRecovery() },
        invalidateCanceledCapture: { [weak self] in self?.canceledCaptureUndo.deliberateEntry() },
        captureAccepted: { [weak self] session, physical in self?.canceledCaptureUndo.accepted(session, physical: physical) },
        ordinaryBusyReason: { [weak self] in self?.localCleanupAdmission.ordinaryBusyReason },
        busyFeedback: { [weak self] reason in self?.hud.show(.notice(reason)) }) }
    lazy var inputRouter = MainActor.assumeIsolated { DictationInputRouter(host: invocation,
        prepare: { [weak self] in self?.preparePhysicalStart(command: false) },
        secureRefused: { [weak self] in self?.showSecureRefusal("No dictation in password fields") }) }
    lazy var startup: ApplicationStartupCoordinator = MainActor.assumeIsolated { ApplicationStartupCoordinator(configure: { [weak self] in
        guard let self else { return }
        let settings = self.store.load()
        self.recordings.configure(settings: settings, error: self.store.lastError)
        self.hud.onPolish = { [weak self] in self?.runSelectedPreset(polish: true) }
        self.hud.onScratchpad = { [weak self] in self?.openScratchpad() }
        self.hud.idleBarSize = HUD.idleSize(settings.hudIdleSize)
        self.hud.showAlways = settings.showHudAlways
        self.recorder.inputDeviceUID = settings.inputDeviceUID
    }, reconcileSpeech: { [weak self] in
        guard let self else { return }
        let settings = self.store.load()
        self.appleSpeechPreparation.configure(settings, valid: self.store.lastError == nil)
        ParakeetAudioEntry.reconcile(settings, valid: self.store.lastError == nil, owner: self.parakeetPreparation)
    }, register: { [weak self] in
        guard let self else { return }; self.automationBroker.register(self.invocation)
    }, services: { [weak self] in
        self?.startUnloadWatcher(); self?.hotkey.start(); self?.updater.start()
    }, migrate: { [weak self] in _ = self?.store.migrateSelectedCredentials() }, setup: { [weak self] in
        guard let self, !self.session.isCapturing, !self.invocation.tryoutActive else { return }
        self.scheduleModelSetup()
    }, warmMic: { [weak self] in
        guard let self else { return }; self.recorder.setWarm(self.store.load().warmMic); self.recorder.resumeWarmthOnExplicitEntry()
    }) }

    // Hub and its window remain lazy until explicit user entry.
    var hubModel: HubModel { hubBootstrap.resolve {
        let test = MicrophoneTestController(capture: RecorderMicrophoneCapture(recorder: recorder), admission: recorder.admission,
            allowed: { [weak self] in
                guard let self else { return false }
                return !self.updater.committing && !self.session.isCapturing && self.recorderGeneration == 0
                    && !MainActor.assumeIsolated { self.invocation.tryoutActive }
            }, permission: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
            playbackAllowed: { [weak self] in self?.hubModel.recoveryPlayback.id == nil })
        activeMicrophoneTest = test
        let m = HubModel(store: store, history: history, recordings: recordings,
            shortcutLabels: hubBootstrap.shortcutLabels, microphoneTest: test, experimentalRetryOwner: experimentalRetryOwner, audioImport: audioImport, templates: templates, meetingHub: meetingHub)
        hubBootstrap.attach(m)
        m.onRetryInput = { [weak self] in self?.hotkey.retryInput() }
        m.localRetryScheduler = { [weak self] operation, work in
            guard let self else { return .failure(LocalCleanupReason.schedulerUnavailable.error) }
            return await self.enqueueLocalHistoryRetry(operation: operation, work: work)
        }
        MainActor.assumeIsolated { m.bindAppleSpeech(appleSpeechPreparation) }
        MainActor.assumeIsolated { m.bindParakeet(parakeetPreparation) }
        m.modelSelectionEpoch = preparationSelectionEpoch
        m.vocabularyBudget = { [weak self] in
            guard let resident = self?.residentRecognition, let budget = resident.client.promptBudget else { return nil }
            return (budget, resident.instance)
        }
        m.preparationSnapshot = nativePreparation.snapshot
        m.onRecognitionPreviewRevoked = { [weak self] in MainActor.assumeIsolated { self?.revokeRecognitionPreview() } }
        m.onPreparationDraftDisabled = { [weak self] in
            MainActor.assumeIsolated { self?.revokeRecognitionPreview() }
            self?.nativePreparation.revokeDraft()
        }
        m.onPreparationConsent = { [weak self] in guard let self else { throw PreparationRefusal.trackingUnavailable }; try self.nativePreparation.prepareConsent($0) }
        m.onPreparationBeforeSave = { [weak self] in try self?.nativePreparation.beforeSave($0) }
        m.onPreparationSaved = { [weak self, weak m] settings in
            guard let self, let m else { return }
            MainActor.assumeIsolated { self.revokeRecognitionPreview() }
            self.preparationSelectionEpoch = m.modelSelectionEpoch
            self.nativePreparation.configure(settings, epoch: m.modelSelectionEpoch)
            MainActor.assumeIsolated { self.appleSpeechPreparation.configure(settings) }
        }
        m.onPreparationSaveFailed = { [weak self] in
            MainActor.assumeIsolated { self?.appleSpeechPreparation.draftChanged() }
            MainActor.assumeIsolated { self?.parakeetPreparation.draftChanged() }
            guard let self, self.nativePreparation.core.isEnabled else { return }; self.nativePreparation.revokeDraft()
        }
        m.onPreparationSaveDeferred = { [weak self, weak m] in
            guard let self, let m else { return }
            Task { [chain = self.processTask] in
                await chain?.value
                await MainActor.run {
                    guard !m.settings.nativePreparationSafeStartEnabled else { return }; m.savePreparationDraft()
                }
            }
        }
        m.onPreparationSelection = { [weak self] epoch, request in
            self?.preparationSelectionEpoch = epoch; self?.nativePreparation.changedSelection(epoch, request: request)
        }
        m.onPreparationAction = { [weak self] action, token in
            self?.templates.cancel("Form canceled."); self?.audioImport.invalidate("Speech settings changed. Choose the file again.")
            MainActor.assumeIsolated { self?.meetingHub.revokePreparation(.whisper) }
        self?.nativePreparation.act(action, token: token)
        }
        m.bindOriginalCopy(originalCopy)
        m.onActivityShadowRevoked = { [weak self] in MainActor.assumeIsolated { self?.revokeActivityShadow() } }
        m.onCanceledCaptureConfigurationChanged = { [weak self] valid in
            self?.canceledCaptureConfigurationInvalid = !valid
            self?.canceledCaptureUndo.configurationChanged(valid: valid)
        }
        m.onCanceledCaptureInvalidate = { [weak self] in self?.canceledCaptureUndo.invalidate() }
        m.onDictionaryProposalResolved = { [weak self] in self?.hud.clearSpelling($0) }
        test.beforeStart = { [weak self] in self?.canceledCaptureUndo.invalidate(); self?.hud.clearSpelling() }
        m.onShortcutBegin = { [weak self] in
            MainActor.assumeIsolated { self?.invocation.beginShortcutRecording() }
        }
        m.onShortcutEnd = { [weak self] lease in MainActor.assumeIsolated { self?.invocation.endShortcutRecording(lease) } }
        MainActor.assumeIsolated { m.bindCatalogDownloads(catalogDownloads, setup: { [weak self] in self?.scheduleModelSetup() }) }
        m.onClearAutomationResult = { [weak self] in MainActor.assumeIsolated { self?.invocation.clearResult() } }
        m.onAutomationEnabledChanged = { [weak self] enabled in MainActor.assumeIsolated { self?.automationBroker.configurationChanged(enabled: enabled) } }
        m.onHistoryCleared = { [weak self] in MainActor.assumeIsolated { self?.invocation.clearResult() } }
        m.onOpenSettingsFile = { [weak self] in self?.openSettings() }
        // nil means "recording" here, so weak-self can't collapse into `??`.
        m.onTryoutStart = { [weak self] in
            guard let self else { return "Parla is shutting down" }
            return self.tryoutStart()
        }
        m.onTryoutCancel = { [weak self] in self?.cancelTryout() }
        m.onPracticeEnd = { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.shortcutPractice.reset(self.hotkey) }
        }
        m.onTryoutStop = { [weak self] done in
            guard let self else { return done("") }
            self.tryoutStop(done)
        }
        m.audioImportPreparationEpoch = { [weak self] in self?.nativePreparation.core.admissionEpoch }
        m.onAudioImport = { [weak self] job, done in
            guard let self else { job.revoke(); job.operation.finish(); done(.failure(CancellationError())); return }
            let request = job.configuration.request
            let factory = self.recognitionFactory(for: request)
            MainActor.assumeIsolated {
                if let next = AudioImportExecution.enqueue(previous: self.processTask, admission: self.localCleanupAdmission,
                    job: job, store: self.store, enter: { [weak self] in
                        guard let self else { throw CancellationError() }
                        try await MainActor.run {
                            if request.selection.engine == .appleSpeech { self.appleSpeechPreparation.deliberateEntry() }
                            try ParakeetAudioEntry.recovery(request, owner: self.parakeetPreparation)
                        }
                    }, load: { [weak self] request in
                        guard let self else { throw CancellationError() }
                        let resident = await MainActor.run { self.residentRecognition }
                        return try await RecognitionAcquisition.acquire(request: request, resident: resident, factory: factory,
                            operation: job.operation, selectionEpoch: job.selectionEpoch, preparationEpoch: job.preparationEpoch)
                    }, done: done) { self.processTask = next }
            }
        }
        m.onRecoveryTranscribe = { [weak self] lease, request, done in
            guard let self else { return done(.failure(RecordingStore.Failure("Parla is shutting down."))) }
            let epoch = self.preparationSelectionEpoch
            let preparationEpoch: UUID? = request.selection.engine == .whisper ? self.nativePreparation.core.admissionEpoch : nil
            let factory = self.recognitionFactory(for: request)
            self.processTask = RecoveryTranscription.enqueue(previous: self.processTask,
                recordings: self.recordings, lease: lease, request: request,
                authorize: { [weak self] in
                    guard let self else { return false }
                    return self.recordings.refreshPolicy(from: self.store)
                }, enter: { [weak self] in
                    guard let self else { throw ParakeetInstallationRefusal.closed }
                    try await MainActor.run {
                        try ParakeetAudioEntry.recovery(request, owner: self.parakeetPreparation)
                    }
                }, load: { [weak self] request in
                    guard let self else { throw RecordingStore.Failure("Parla is shutting down.") }
                    let resident = await MainActor.run { self.residentRecognition }
                    return try await RecognitionAcquisition.acquire(request: request, resident: resident,
                        factory: factory, operation: lease.operation, selectionEpoch: epoch, preparationEpoch: preparationEpoch)
                }, done: done)
        }
        m.onScratchpadDictionaryDraftChanged = { [weak self] in MainActor.assumeIsolated { self?.scratchpad.configurationChanged() } }
        m.onMouseBindingSaved = { [weak self] in self?.hotkey.reloadMouseConfiguration() }
        m.onSaved = { [weak self] in
            guard let self else { return }
            let s = self.store.load()
            MainActor.assumeIsolated { self.automationBroker.configurationChanged(enabled: s.automationEnabled) }
            self.hud.idleBarSize = HUD.idleSize(s.hudIdleSize)
            self.hud.showAlways = s.showHudAlways
            self.recorder.inputDeviceUID = s.inputDeviceUID
            // Apply the warm-mic setting and warm the new mic in one call. A warm
            // engine still running on the OLD one is left alone (see setWarm());
            // start() rebinds it, so the first press after a mic switch is cold but
            // correct — accepted over a rebind here, which would tear the tap down
            // mid-capture when hands-free is latched. Turning the setting off here
            // is what puts the mic indicator out without a relaunch.
            self.recorder.setWarm(s.warmMic)
            // The Hub's model picker writes whisperModelPath through this same
            // save, so a changed path is the signal to swap the loaded context.
            // A non-Whisper selection (e.g. Cloud with the same path) releases the resident there.
            if (s.whisperModelPath ?? WhisperTranscriber.defaultModelPath()) != self.lastGoodModelPath
                || RecognitionRequest(settings: s).selection.engine != .whisper {
                self.scheduleModelSetup()
            }
        }
        m.modelLoaded = modelReady
        return m
    } }
    lazy var hubController = HubWindowController(model: hubModel)
    lazy var shortcutPractice = MainActor.assumeIsolated {
        ShortcutPractice(session: session, hub: hubBootstrap, isKey: { [unowned self] in self.hubController.isKey })
    }
    lazy var scratchpad = MainActor.assumeIsolated { ScratchpadController.application(store: store) }

    @objc func openHub() {
        templates.cancel("Form canceled.")
        hubController.show()
        if nativePreparation.cachedRefusal == nil { MainActor.assumeIsolated { startup.enterSetup() } }
    }
    @objc func openTemplates() {
        hubModel.requestedPage = .templates; hubModel.templatesPageActive = true
        hubController.show(templatesOnly: true)
    }
    @objc func openAudioImport() {
        templates.cancel("Form canceled.")
        hubModel.requestedPage = .audioImport
        hubModel.audioImportPageActive = true
        hubController.show(audioImportOnly: true)
    }
    @objc func openNativePreparation() { templates.cancel("Form canceled."); hubModel.requestedPage = .safeStart; hubController.show(preparationOnly: true) }
    @objc func openScratchpad() { MainActor.assumeIsolated { scratchpad.show() } }

    // Opening Parla again from Finder/Spotlight while it runs lands here, not on
    // the single-instance alert. Show the Hub: macOS can hide the menu-bar icon
    // (notch overflow, Menu Bar settings), and then this is the only way in.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openHub()
        return false
    }

    lazy var termination = TerminationCoordinator(clipboard: Inserter.beginClipboardShutdown,
        updater: { [weak self] reply in self?.updater.shouldTerminate(reply) },
        download: { [weak self] reply in MainActor.assumeIsolated { self?.catalogDownloads.beginShutdown(reply) } },
        cancelDownload: { [weak self] in MainActor.assumeIsolated { self?.catalogDownloads.cancelShutdown() } },
        preparation: { [weak self] reply in
            guard let self else { reply(false); return }
            self.nativePreparation.beginShutdown(chain: { [weak self] in self?.processTask }, reply: reply)
        }, cancelPreparation: { [weak self] in self?.nativePreparation.cancelShutdown() },
        appleSpeech: { [weak self] reply in
            MainActor.assumeIsolated {
                guard let self else { reply(false); return }
                self.appleSpeechPreparation.beginShutdown(chain: { self.processTask }, reply: reply)
            }
        }, cancelAppleSpeech: { [weak self] in MainActor.assumeIsolated { self?.appleSpeechPreparation.cancelShutdown() } },
        parakeet: { [weak self] reply in
            MainActor.assumeIsolated {
                guard let self else { reply(false); return }
                self.parakeetPreparation.beginShutdown(chain: { self.processTask }, reply: reply)
            }
        }, cancelParakeet: { [weak self] in MainActor.assumeIsolated { self?.parakeetPreparation.cancelShutdown() } },
        localCleanup: { [weak self] reply in
            MainActor.assumeIsolated {
                guard let self else { reply(false); return }
                self.localCleanupAdmission.beginShutdown(chain: { self.processTask }, reply: reply)
            }
        }, cancelLocalCleanup: { [weak self] in MainActor.assumeIsolated { self?.localCleanupAdmission.cancelShutdown() } },
        savedImports: { [weak self] reply in
            guard let self else { reply(false); return }; self.savedImports.beginShutdown(reply)
        }, cancelSavedImports: { [weak self] in self?.savedImports.cancelShutdown() },
        meeting: { [weak self] reply in
            MainActor.assumeIsolated { guard let self else { reply(false); return }; self.meetingHub.beginShutdown(reply) }
        }, cancelMeeting: { [weak self] in MainActor.assumeIsolated { self?.meetingHub.cancelShutdown() } },
        experimentalRetry: { [weak self] reply in
            MainActor.assumeIsolated {
                guard let owner = self?.experimentalRetryOwner else { reply(true); return }
                owner.beginShutdown(reply)
            }
        }, cancelExperimentalRetry: { [weak self] in
            MainActor.assumeIsolated { self?.experimentalRetryOwner.cancelShutdown() }
        },
        cancelClipboard: Inserter.cancelClipboardShutdown,
        cancelUpdater: { [weak self] in self?.updater.cancelTerminationIntent() },
        reply: { NSApp.reply(toApplicationShouldTerminate: $0) },
        failure: { [weak self] in
            self?.canceledCaptureUndo.quitCanceled()
            MainActor.assumeIsolated { self?.invocation.quitRefused() } // before the message, which its progress pill would cover
            let message = self?.savedImports.shutdownRefusal.map { "Couldn’t quit: " + $0 } ?? (self?.nativePreparation.core.persistenceFailed == true
                ? "Couldn’t quit: Safe Start couldn’t save. Open Safe Start."
                : "Couldn’t quit: your clipboard hasn’t been restored yet.")
            NSLog("%@", "Parla quit refused: \(message)")
            self?.hud.show(.error(message))
        }, onIntent: { [weak self] in guard let self else { return }; MainActor.assumeIsolated { self.meetingHub.reserveShutdown() }; Self.cleanupFailoverIntent(self.store); Self.guidedQuitIntent(self.templates, imports: self.audioImport) })

    lazy var canceledCaptureTermination = CanceledCaptureTermination(undo: canceledCaptureUndo, coordinator: termination)

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if MainActor.assumeIsolated({ localCleanupAdmission.hasOrdinaryFailover }), session.isCapturing {
            hud.show(.notice("Finish or cancel the recording before quitting."))
            return .terminateCancel
        }
        MainActor.assumeIsolated { revokeRecognitionPreview(); revokeActivityShadow() }
        cancelTryout()
        scratchpad.quitIntent()
        return canceledCaptureTermination.request()
    }

    func applicationDidResignActive(_ notification: Notification) { templates.park(); activeMicrophoneTest?.lifecycle(.resign); scratchpad.focusLost() }

    func applicationWillTerminate(_ notification: Notification) {
        templates.cancel("Form canceled.")
        audioImport.invalidate("Import canceled.")
        MainActor.assumeIsolated { revokeRecognitionPreview(); revokeActivityShadow() }
        canceledCaptureUndo.shutdown()
        clearDictationRecovery()
        activeMicrophoneTest?.lifecycle(.quit)
        MainActor.assumeIsolated { automationBroker.quit() }
        captureDiagnostics.clear()
        hubModel.clearDiagnostics()
        hubModel.stopRecoveryPlayback()
        scratchpad.quitIntent()
        scratchpad.save() // flush a pending debounced edit
        MainActor.assumeIsolated { meetingHub.saveEdits() } // and an open draft on the Notes page
        hubModel.flushPendingSave() // and a Hub edit still inside its debounce
        releaseRecognitionForExit()
    }

    /// ggml frees its Metal device from a C++ static destructor at exit(), and a
    /// whisper context still alive then aborts in ggml_metal_rsets_free (the
    /// failure parla-eval's quit() avoids). Drop every whisper owner before exit
    /// so whisper_free runs while the device is still up. The updater's quit
    /// watchdog calls applicationWillTerminate before exit(0), so it lands here too.
    func releaseRecognitionForExit() {
        let hadResident = residentRecognition != nil
        weak var client = residentRecognition?.client
        let released = Self.releaseAfterDrain(processTask) {
            recognitionHandles.removeAll(); residentRecognition = nil
        }
        if !released { NSLog("%@", "Parla quit: work still queued; resident recognition not released"); return }
        guard hadResident else { return }
        NSLog("%@", client == nil ? "Parla quit: released resident recognition" : "Parla quit: resident recognition still retained elsewhere")
    }

    /// Runs `release` once `chain` has finished, blocking the caller at most
    /// `timeout`. A pass still on the chain owns the ctx and freeing it mid-pass
    /// is a crash, so a chain that doesn't drain in time (it may itself need
    /// the main thread) skips the release instead of deadlocking.
    static func releaseAfterDrain(_ chain: Task<Void, Never>?, timeout: TimeInterval = 2, release: () -> Void) -> Bool {
        if let chain {
            let drained = DispatchSemaphore(value: 0)
            Task.detached { await chain.value; drained.signal() }
            guard drained.wait(timeout: .now() + timeout) == .success else { return false }
        }
        release()
        return true
    }

    /// Safe-to-restart, decided and claimed in one main-actor turn: no session,
    /// the processTask chain drained (transcription, polish, delivery), and no
    /// clipboard restore still owed. `isCapturing` alone is false through all
    /// of those. On true, new dictations are refused until the relaunch.
    @MainActor func claimRestartIfSafe() async -> Bool {
        if localCleanupAdmission.hasOrdinaryFailover, session.isCapturing {
            hud.show(.notice("Finish or cancel the recording before restarting."))
            return false
        }
        // Reserving revokes work in flight, so a busy session refuses first.
        guard session.state == .idle else { return false }
        Self.cleanupFailoverIntent(store)
        audioImport.invalidate("Import canceled.")
        revokeActivityShadow()
        revokeRecognitionPreview()
        cancelTryout()
        let claimed = await Self.withSavedImportRestart(savedImports, parakeet: parakeetPreparation,
            apple: appleSpeechPreparation, local: localCleanupAdmission, experimental: experimentalRetryOwner, guided: templates,
            chain: { self.processTask }, reservation: importRestartReservation, meeting: meetingHub, releaseClaim: { [self] in
                catalogDownloads.releaseRestartReservation(); nativePreparation.core.releaseRestart()
            }) { [self] in
                canceledCaptureUndo.shutdown()
                let allowed = await nativePreparation.claimRestart(chain: { self.processTask }, allowed: {
                    self.session.state == .idle && !Inserter.clipboardRestorePending && !self.catalogDownloads.isActive
                        && self.meetingHub.restartReady() && self.savedImports.restartReady() && self.activeMicrophoneTest?.ownsSession != true && self.templates.readyForRestart
                        && self.appleSpeechPreparation.restartReady() && self.parakeetPreparation.restartReady()
                }, claimOther: { self.catalogDownloads.claimRestartIfIdle() }, rejected: {})
                guard allowed else { return false }
                clearDictationRecovery()
                updater.committing = true
                return true
            }
        if !claimed { canceledCaptureTermination.restartFailed() }
        return claimed
    }

    /// Shipping app/updater composition. Reserve every concrete participant in
    /// one actor turn, then drain. A rejection unwinds only acquired reservations.
    @MainActor static func withSavedImportRestart(_ saved: SavedAudioImportOwner,
        parakeet: ParakeetPreparation, apple: AppleSpeechPreparation, local: LocalCleanupAdmission,
        experimental: ExperimentalHistoryRetryOwner, guided: GuidedTemplateOwner? = nil, chain: @escaping () -> Task<Void,Never>?,
        reservation: ImportRestartReservation? = nil, meeting: MeetingHubController? = nil, releaseClaim: @escaping () -> Void = {},
        claim: () async -> Bool) async -> Bool {
        guided?.cancel("Form canceled.")
        guard reservation?.isHeld != true else { return false }
        parakeet.deliberateEntry(); apple.deliberateEntry() // reopens a canceled quit, never a pending one
        var releases: [() -> Void] = []
        var claimed = false
        defer { if !claimed { for release in releases.reversed() { release() } } }
        guard parakeet.reserveRestart() else { return false }; releases.append { parakeet.releaseRestart() }
        guard apple.reserveRestart() else { return false }; releases.append { apple.releaseRestart() }
        guard local.reserveRestart() else { return false }; releases.append { local.releaseRestart() }
        guard experimental.reserveRestart() else { return false }; releases.append { experimental.releaseRestart() }
        guard saved.reserveRestart() else { return false }; releases.append { saved.releaseRestart() }
        if let meeting { guard meeting.reserveRestart() else { return false }; releases.append { meeting.releaseRestart() } }
        if let meeting { guard await meeting.drainRestart() else { return false } }
        await saved.drain()
        guard saved.restartReady() else {
            saved.notice(saved.shutdownRefusal ?? "Can’t restart yet. Try again in a moment.")
            return false
        }
        await experimental.drainRestart()
        guard await parakeet.drainRestart(chain: chain) else { return false }
        await apple.retireForRestart()
        guard guided?.readyForRestart != false else { return false }
        claimed = await claim()
        if claimed { reservation?.retain(releases + [releaseClaim]) }
        return claimed
    }

    @MainActor func enqueueLocalHistoryRetry(operation: PendingOperation, work: @escaping () async -> LocalHistoryRetryResult) async -> LocalHistoryRetryResult {
        guard localCleanupAdmission.admit(operation) else { return .failure(LocalCleanupReason.schedulerUnavailable.error) }
        return await withCheckedContinuation { continuation in
            processTask = LocalHistoryRetryQueue.enqueue(previous: processTask, operation: operation, work: work) { result in
                self.localCleanupAdmission.exited(operation)
                continuation.resume(returning: result)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setStatus("🎤")
        installMainMenu()
        buildMenu()
        CorrectionWatcher.shared.onProposal = { [weak self] proposal in
            let proposals = DictionaryLearner.Store.shared
            let added = proposals.add(proposal)
            guard let self else { return }
            if added {
                NSLog("Parla learn: proposed a dictionary correction")
                self.hubBootstrap.existingHub?.dictionaryProposals = proposals.pending
            }
            let dictating = self.session.state != .idle || self.session.pendingOperation != nil
                || self.tryoutOperation != nil || self.meetingRecording || !self.recorder.admission.isAvailable
            self.hud.offerSpelling(proposal, added: added, dictating: dictating) { [weak self] dismissed in
                self?.hubModel.resolveDictionaryProposal(proposal, dismissed: dismissed)
            }
        }
        WittyLink.shared.onNotchReleased = { [weak self] in self?.hud.wittyReleasedNotch() }
        WittyLink.shared.onNotchTaken = { [weak self] in self?.hud.wittyTookNotch() }
        WittyLink.shared.readiness = { [weak self] in self?.wittyReadiness ?? .isReady }
        WittyLink.shared.onMessage = { WittyKeySync.shared.handle($0) }
        // A received key takes AI Cleanup's save path; through the Hub when it exists, so its drafts and status follow.
        WittyKeySync.shared.save = { [weak self] scope, key in
            guard let self else { return }
            if let hub = self.hubBootstrap.existingHub { try hub.changeCredential(scope: scope, replacement: key) }
            else { try self.store.saveCredential(scope: scope, replacement: key) }
        }
        WittyKeySync.shared.remove = { [weak self] scope in
            guard let self else { return }
            if let hub = self.hubBootstrap.existingHub { try hub.changeCredential(scope: scope, replacement: nil) }
            else { _ = try self.store.saveCredential(scope: scope, replacement: nil) }
        }
        WittyLink.shared.start() // after `hud` exists; Witty connects as a client
        // No proven intent-specific launch discriminator exists. All launches
        // register passively; setup/model+mic warmup starts at explicit user entry.
        // The Hub remains reachable from the menu and Finder reopen.

        recorder.onLevel = { [weak self] level in
            DispatchQueue.main.async { self?.hud.push(level: level); self?.spinTarget = min(1, level * 8) }
        }

        // Capture ended without an fn-up: the 10-minute cap (which is also the
        // ceiling on a forgotten hands-free latch) or a mic that disappeared.
        // The machine finalizes it exactly as fn-up does, minus the fn-up stamp.
        recorder.onEnd = { [weak self] reason in
            guard let self else { return }
            // The generation is read HERE, on the tap thread as the capture ends,
            // not inside the hop: reading it at delivery time would make the
            // machine's `s.gen == g` check a tautology, and an fn-down landing in
            // between would rename this stale end as the new dictation's and
            // finalize a session that just started recording.
            let gen = self.capturingGen.withLock { $0 }
            DispatchQueue.main.async {
                // Unlatch the hotkey monitor with it, or it swallows the user's
                // next Space/Return/Esc as the stop of a session that is gone.
                // Only for the capture still in the foreground: a stale end must
                // not unlatch the press that superseded it.
                if gen != 0, self.capturingGen.withLock({ $0 }) == gen { self.hotkey.endSession() }
                MainActor.assumeIsolated { self.inputRouter.captureEnded(generation: gen, reason: reason) }
            }
        }

        hotkey.onEdge = { [weak self] edge in
            guard let self else { return }
            NSLog("Parla: fn edge %@", "\(edge)")
            if MainActor.assumeIsolated({ self.shortcutPractice.route(edge) }) { return }
            switch edge {
            case .down(let command):
                let nextGen = self.session.gen + 1
                if let event = self.preparePhysicalStart(command: command) {
                    _ = MainActor.assumeIsolated { self.invocation.keyboard(event) }
                }
                if self.session.gen != nextGen { self.selectionDestinations[nextGen] = nil }
            case .up(let short):
                // Short tap = accidental Globe press (emoji/input switch): abort
                // silently, never run whisper. Recording still STARTED on fn-down
                // so we don't clip speech onset; we just discard it here.
                _ = MainActor.assumeIsolated { self.invocation.keyboard(short ? .cancelRequested(silent: true, reason: .shortRelease) : .stopRequested) }
            case .cancel:
                // Esc, or a real key pressed while fn was held (fn+arrow): abort.
                _ = MainActor.assumeIsolated { self.invocation.keyboard(.cancelRequested(silent: false, reason: .explicitCancel)) }
            case .handsFree:
                // fn+Space latched: same recording, but tell the user Space took —
                // the pill relabels and a pop confirms fn can be released.
                _ = MainActor.assumeIsolated { self.invocation.keyboard(.handsFreeLatched) }
            case .runSelectedPreset:
                self.runSelectedPreset()
            case .pasteLast:
                guard let text = self.history.entries.first?.best else { return }
                self.pasteWhenModifiersClear(text)
            case .openScratchpad:
                MainActor.assumeIsolated { self.scratchpad.show() }
            case .toggleNote:
                MainActor.assumeIsolated { self.noteControls.toggle() }
            case .dismiss:
                self.hud.dismiss()
            }
        }
        hotkey.onMouseEdge = { [weak self] edge in
            guard let self else { return }
            MainActor.assumeIsolated { self.inputRouter.mouse(edge, practice: self.shortcutPractice) }
        }
        // S3 for mouse dictation: the tap refuses the press while a note owns the microphone.
        hotkey.onMouseRefused = { [weak self] in MainActor.assumeIsolated { _ = self?.noteControls.refuseDictation() } }
        hotkey.onTapStatus = { [weak self] status in self?.hubBootstrap.updateTapStatus(status) }
        MainActor.assumeIsolated { startup.bootstrap() }
    }

    /// Shared guarded physical start preparation; mouse chooses ordinary hold
    /// dictation, keyboard retains shift/selection command semantics.
    func preparePhysicalStart(command: Bool) -> DictationSession.Event? {
        // S3: one microphone owner. Refused first, so no dictation pill replaces the note's.
        if MainActor.assumeIsolated({ noteControls.refuseDictation() }) { return nil }
        if !command, let reason = MainActor.assumeIsolated({ localCleanupAdmission.ordinaryBusyReason }) {
            hud.show(.notice(reason)); return nil
        }
        guard recorder.admission.allowsKeyboard else { return nil }
        // The app is being swapped out: the relaunch would cut this off.
        guard !updater.committing else {
            hud.show(.notice("Updating Parla…"))
            return nil
        }
        guard axGranted else {
            hud.show(.error("Allow Parla in System Settings → Privacy & Security → Accessibility"))
            return nil
        }
        // Latch the settings for the whole dictation: the streaming loop
        // and both legs read the latched value instead of stat()ing the
        // file every ~300ms pass. The re-read-only-if-changed cache lives
        // in SettingsStore.load() so all ten call sites get it.
        var settings = store.load()
        guard store.lastError == nil else { session.revokeActivityShadow(); hud.show(.error("Fix settings.json before dictating")); return nil }
        let appID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let destination = ProfileDestination(bundleID: appID,
            browserURL: settings.profiles.isEmpty ? nil : Inserter.focusedBrowserURL(bundleID: appID))
        let focus = Inserter.focusTarget()
        guard focus != .secure else { showSecureRefusal("No dictation in password fields"); return nil }
        let selection = command ? Inserter.selectedText() : nil
        if command, selection == nil { hud.show(.error("Select text first")); return nil }
        if !command, settings.outputMode == .selectedPreset {
            do { _ = try settings.selectedTransformPreset() }
            catch { hud.show(.error("Choose a preset in Rewrite Presets first")); return nil }
        }
        let refusal = MainActor.assumeIsolated {
            ParakeetAudioEntry.physical(settings, destination: destination, owner: parakeetPreparation, command: command)
        }
        if let refusal { hud.show(.error(refusal)); return nil }
        // Keep recognition and profile values frozen while carrying migration's
        // credential fields. A refused ASR entry never reaches this boundary.
        MainActor.assumeIsolated { appleSpeechPreparation.deliberateEntry() }
        _ = store.migrateSelectedCredentials()
        let migrated = store.load()
        settings.anthropicApiKey = migrated.anthropicApiKey; settings.cleanup.apiKey = migrated.cleanup.apiKey
        var providerSettings = settings; providerSettings.cleanupEnabled = true
        let configured = cleanupIsConfigured(settings: providerSettings,
            env: ProcessInfo.processInfo.environment, credentials: store.credentials)
        guard command else {
            settings = store.preparingPhysicalSurroundingText(settings, destination: destination, live: liveTyping)
            return .startDictation(settings: settings, cleanupConfigured: configured,
                live: liveTyping, recognitionDestination: destination,
                cleanupFailoverGrant: store.captureCleanupFailoverGrant(settings: settings, origin: .physicalOrdinary))
        }
        let token = Inserter.Destination()
        let nextGen = session.gen + 1
        selectionDestinations[nextGen] = token
        let target = LandingProbe(focus: focus, bundleID: appID, appName: NSWorkspace.shared.frontmostApplication?.localizedName,
            browserURL: focus == .secure ? nil : Inserter.focusedBrowserURL(bundleID: appID),
            singleLine: focus == .secure ? false : Inserter.focusedFieldIsSingleLine())
        return .startCommand(settings: settings, cleanupConfigured: configured,
                             focus: focus, selection: selection,
                             recognitionDestination: destination, transformTarget: target)
    }

    /// The launch Apple event marks an SMAppService login-item start. Only
    /// meaningful during applicationDidFinishLaunching, while that event is current.
    static var launchedAtLogin: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// App version from the bundle's Info.plist (CFBundleShortVersionString).
    /// nil under `swift run` (no bundle), which the update check reads as a failure.
    static var appVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }


    /// ⌃⌘V is still physically held when the pasteLast edge fires; typing while
    /// real modifiers are down risks the app reading them alongside our events.
    /// Wait for release (max ~1s), then insert; give up with a toast — the text
    /// stays in history for another try.
    func pasteWhenModifiersClear(_ text: String, tries: Int = 20) {
        if NSEvent.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty {
            insertStoredText(text)
        } else if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.pasteWhenModifiersClear(text, tries: tries - 1)
            }
        } else {
            hud.show(.error("Release the keys and try again"))
        }
    }

    /// Every `.secure` refusal's toast, and its only log line: the refusal at
    /// fn-down logged nothing, so "it said password field in a plain text box"
    /// left no trace to diagnose. The frontmost app is the one lead there is.
    func showSecureRefusal(_ passwordField: String) {
        templates.cancel("Form canceled because a password field was active.")
        audioImport.invalidate("Import canceled because a password field was active.")
        clearDictationRecovery()
        MainActor.assumeIsolated {
            invocation.secureRefusal {
                let message = Inserter.secureRefusalMessage(passwordField)
                NSLog("Parla secure refusal: %@ (frontmost: %@)", message,
                      NSWorkspace.shared.frontmostApplication?.localizedName ?? "none")
                hud.show(.error(message))
            }
        }
    }

    /// History can outlive its source app. Resolve the target at the keystroke,
    /// then flatten newlines where Return would fire: terminals run commands,
    /// chat apps (Slack, Discord, etc.) send the message.
    func insertStoredText(_ text: String) {
        clearDictationRecovery()
        // Mid-swap: the relaunch would exit before this paste's clipboard restore.
        guard !updater.committing else { return hud.show(.notice("Updating Parla…")) }
        // The ONE insertion path with no secure-field check otherwise: ⌃⌘V and
        // the history menu would type a stored transcript straight into a
        // password field — the single invariant the rest of the app never
        // breaks. The text stays in history for a retry somewhere sane.
        guard Inserter.focusTarget() != .secure else {
            showSecureRefusal("Not supported in password fields")
            return
        }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let category = TextRules.category(bundleID: bundleID,
                                          browserURL: Inserter.focusedBrowserURL(bundleID: bundleID))
        let flattened = category == .terminal || category == .chat || Inserter.focusedFieldIsSingleLine()
        if !insertionExecutor.insertStored(flattened ? TextRules.flattenForTerminal(text) : text) {
            hud.show(.error(axGranted ? "Paste failed — copy the transcript from History" : "Allow Accessibility access for Parla"))
        }
    }

    /// Explicit setup and warmup remain one owned child of the existing native-exit barrier.
    func scheduleModelSetup() {
        onMainActor { WittyLink.shared.readinessChanged() } // a model was installed or selected
        let selectedSettings = store.load()
        let selectedRequest = RecognitionRequest(settings: selectedSettings)
        if selectedRequest.selection.engine != .whisper {
            MainActor.assumeIsolated {
                if selectedRequest.selection.engine == .parakeet {
                    parakeetPreparation.configure(selectedSettings, valid: store.lastError == nil)
                } else { appleSpeechPreparation.configure(selectedSettings, valid: store.lastError == nil) }
            }
            residentRecognition = nil; lastGoodModelPath = nil; modelReady = false
            hubModel.observedRecognition = nil; hubModel.modelLoaded = false
            return
        }
        if nativePreparation.core.isEnabled { scheduleGuardedPreparation(); return }
        let request = RecognitionRequest(settings: store.load()), epoch = hubModel.modelSelectionEpoch
        let operation = PendingOperation(name: "Setup model"), factory = recognitionFactory
        processTask = PendingOperationQueue.enqueue(previous: processTask, operation: operation, completes: true, work: {
            let admitted = await MainActor.run {
                !self.session.isCapturing && !self.invocation.tryoutActive && self.recorder.admission.allowsKeyboard
                    && epoch == self.hubModel.modelSelectionEpoch && request == RecognitionRequest(settings: self.store.load())
            }
            guard admitted else { return }
            do {
                let handle = try await RecognitionAcquisition.acquire(request: request, resident: nil, factory: factory, operation: operation)
                _ = await handle.recognize([Float](repeating: 0, count: 16_000), pass: .warmup,
                    shouldAbort: { operation.shouldAbort || self.capturingGen.withLock { $0 != 0 } })
                NSLog("Parla: whisper warmup done")
                await MainActor.run {
                    guard !operation.shouldAbort, !self.session.isCapturing, !self.invocation.tryoutActive,
                          RecognitionAcquisition.mayPromote(handle, global: request, epoch: epoch,
                            currentEpoch: self.hubModel.modelSelectionEpoch,
                            current: RecognitionRequest(settings: self.store.load()), factory: factory) else { return }
                    self.residentRecognition = handle.resident
                    self.modelReady = true; self.lastGoodModelPath = request.modelPath
                    self.hubModel.observedRecognition = (handle.request.selection, handle.client.capabilities)
                    self.lastModelUse = Date(); self.hubModel.modelLoaded = true; self.showIdle()
                }
            } catch {
                await MainActor.run {
                    guard !operation.shouldAbort, !self.session.isCapturing, !self.invocation.tryoutActive,
                          epoch == self.hubModel.modelSelectionEpoch, request == RecognitionRequest(settings: self.store.load()) else { return }
                    self.lastGoodModelPath = nil; self.residentRecognition = nil; self.modelReady = false
                    self.hubModel.observedRecognition = nil; self.hubModel.modelLoaded = false
                    self.hud.show(.error((error as? DictationLanguageRefusal)?.description ?? "Speech model unavailable — check General"))
                    self.showIdle()
                }
            }
        })
    }

    /// 10 s idle watcher. It refuses to unload while recording and touches the
    /// activity stamp instead (Handy's shape), and the free itself is queued on
    /// the processTask chain so it can never race a whisper pass — the ctx
    /// isn't reentrant and freeing it mid-pass is a crash, not a leak.
    func startUnloadWatcher() {
        unloadTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, self.residentRecognition != nil else { return }
            if self.session.isCapturing { self.lastModelUse = Date(); return }
            let idle = Date().timeIntervalSince(self.lastModelUse)
            guard self.unloadPolicy.shouldUnloadOnTick(idle: idle, recording: false) else { return }
            self.unloadModel(reason: "idle \(Int(idle))s")
        }
    }

    func unloadModel(reason: String) {
        processTask = Task { [prev = processTask] in
            await prev?.value
            await MainActor.run {
                // A dictation may have started while we waited in the queue.
                guard !self.session.isCapturing, self.residentRecognition != nil else { return }
                self.residentRecognition = nil
                NSLog("%@", "Parla: whisper model unloaded (\(reason))")
            }
        }
    }

    /// The `.immediately` policy, handled here rather than on the tick so it
    /// can only ever fire between dictations.
    func unloadAfterTranscription() {
        guard unloadPolicy.unloadsAfterTranscription else { return }
        DispatchQueue.main.async { [self] in
            guard !session.isCapturing else { return }
            unloadModel(reason: "policy: immediately")
        }
    }

    func requestPermissions() {
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            if !ok { NSLog("Parla: microphone permission denied") }
        }
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            NSLog("Parla: grant Accessibility permission in System Settings")
        }
    }

    var micGranted: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    var axGranted: Bool { AXIsProcessTrusted() }

    /// Menu-bar glyph rendered from the app logo (waveform). isTemplate lets macOS
    /// tint it for the light/dark menu bar. nil under `swift run` (no bundle) → we
    /// fall back to the 🎤 emoji. Sized to ~18pt tall, keeping the logo's aspect.
    static let menuBarIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "menubar", withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = true
        let h = 18.0
        img.size = NSSize(width: h * img.size.width / img.size.height, height: h)
        return img
    }()

    /// Idle menu-bar state: the logo glyph when healthy, ⚠️ if anything needs the
    /// user's attention (no model, broken settings.json, missing permission).
    /// store.lastError reflects the most recent load() — refreshed at launch, and on
    /// any dictation or menu open that finds settings.json changed.
    private func showMeetingIndicator() {
        stopSpin()
        statusItem.button?.image = NSImage(systemSymbolName:"record.circle.fill",accessibilityDescription:"Note recording active")
        statusItem.button?.contentTintColor = .systemRed
        statusItem.button?.title = " Recording"
        statusItem.button?.toolTip = "Parla is recording a note. Use Stop and save in this menu to stop."
    }
    func showIdle() {
        onMainActor { WittyLink.shared.readinessChanged() } // the health reconcile point (model load, menu open, meeting end)
        if meetingRecording { showMeetingIndicator(); return }
        stopSpin()
        statusItem.button?.contentTintColor = nil
        statusItem.button?.toolTip = nil
        // modelReady, not `transcriber != nil`: an idle unload is not a problem
        // the user needs to see a ⚠️ about.
        let request = RecognitionRequest(settings: store.load())
        let ready: Bool
        switch request.selection.engine {
        case .whisper: ready = modelReady
        case .appleSpeech: ready = MainActor.assumeIsolated { appleSpeechPreparation.cachedRefusal(for: request) == nil }
        case .parakeet: ready = MainActor.assumeIsolated { parakeetPreparation.cachedRefusal(for: request) == nil }
        case .cloud: ready = true // a .cloud selection is already consented with a valid URL; failures fall back to local
        case .invalid: ready = false
        }
        let healthy = ready && store.lastError == nil && !history.needsAttention && micGranted && axGranted
        if healthy, let icon = Self.menuBarIcon {
            statusItem.button?.title = ""
            statusItem.button?.image = icon
        } else {
            setStatus(healthy ? "🎤" : "⚠️")
        }
    }

    /// Recording state: keep the logo glyph (the HUD pill already shows the live
    /// recording state); 🔴 only as the unbundled `swift run` fallback.
    func showRecording() {
        if meetingRecording { showMeetingIndicator(); return }
        if let icon = Self.menuBarIcon {
            statusItem.button?.title = ""
            statusItem.button?.image = icon
            startSpin()
        } else {
            setStatus("🔴")
        }
    }

    /// 30 fps while recording. Speed eases up fast when you talk and coasts down
    /// when you pause. Same numbers as website/assets/parla-sphere.js.
    func startSpin() {
        guard spinTimer == nil, let icon = Self.menuBarIcon,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        spinTarget = 0; spinLevel = 0; spinSpeed = 0.12; spinAngle = 0
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            let dt = 1.0 / 30, level = Double(self.spinTarget)
            self.spinLevel += (level - self.spinLevel) * (1 - exp(-dt / (level > self.spinLevel ? 0.05 : 0.2)))
            let speed = 0.12 + 1.5 * self.spinLevel // rad/s
            self.spinSpeed += (speed - self.spinSpeed) * (1 - exp(-dt / (speed > self.spinSpeed ? 0.25 : 0.8)))
            self.spinAngle += dt * self.spinSpeed
            self.statusItem.button?.image = Self.sphereIcon(angle: self.spinAngle, size: icon.size)
        }
        RunLoop.main.add(timer, forMode: .common) // keep turning while the menu is open
        spinTimer = timer
    }

    func stopSpin() { spinTimer?.invalidate(); spinTimer = nil }

    /// One frame: the logo's pills on a ball's equator, 30° apart, drawn back to
    /// front with a cut gap so they never merge. Angle 0 is the logo pose.
    static func sphereIcon(angle: Double, size: NSSize) -> NSImage? {
        let w = Int(size.width * 2), h = Int(size.height * 2) // ponytail: fixed 2x, fine on 1x screens too
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let unit = min(Double(w) / 510, Double(h) / 540), cx = Double(w) / 2, cy = Double(h) / 2
        var pills: [(depth: Double, x: Double, rx: Double, ry: Double)] = []
        for i in 0..<12 {
            let l = (angle + Double(i) * .pi / 6 + .pi).truncatingRemainder(dividingBy: 2 * .pi) - .pi
            guard abs(l) < .pi / 2 else { continue }
            let scale = 1 - 0.59 * pow(1 - cos(l), 0.62)
            let rim = max(0, min(1, (.pi / 2 - abs(l)) / 0.42))
            let rx = 62 * scale * rim
            guard rx * unit > 0.3 else { continue }
            pills.append((abs(l), 235 * sin(l), rx, 268 * scale * (0.6 + 0.4 * rim)))
        }
        ctx.setFillColor(.black)
        for p in pills.sorted(by: { $0.depth > $1.depth }) {
            for (mode, grow) in [(CGBlendMode.clear, 22.0), (.normal, 0)] {
                ctx.setBlendMode(mode)
                ctx.fillEllipse(in: CGRect(x: cx + (p.x - p.rx - grow) * unit, y: cy - (p.ry + grow) * unit,
                                           width: 2 * (p.rx + grow) * unit, height: 2 * (p.ry + grow) * unit))
            }
        }
        guard let cg = ctx.makeImage() else { return nil }
        let img = NSImage(cgImage: cg, size: size)
        img.isTemplate = true
        return img
    }

    // Text/emoji states (… transcribing, ⚠️ error) clear any logo image
    // first so they don't render side by side.
    func setStatus(_ s: String) {
        if meetingRecording { showMeetingIndicator(); return }
        stopSpin()
        statusItem.button?.image = nil
        statusItem.button?.title = s
    }

    func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        shortcutMenuObserver = Self.observeShortcutHints(in: menu, labels: hubBootstrap.shortcutLabels, store: store)
    }

    // LSUIElement apps get no main menu by default, and macOS dispatches
    // ⌘C/⌘V/⌘X/⌘A through the main menu's Edit items — without this, paste
    // doesn't work in any hub/scratchpad text field.
    func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(NSMenuItem(title: "Voice Templates…", action: #selector(openTemplates), keyEquivalent: ""))
        appItem.submenu?.addItem(NSMenuItem(title: "Import Audio…", action: #selector(openAudioImport), keyEquivalent: ""))
        appItem.submenu?.addItem(NSMenuItem(
            title: "Quit Parla", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        edit.addItem(.separator())
        let spelling = NSMenuItem(title: "Dictionary spelling…", action: #selector(ScratchpadController.dictionarySpelling(_:)), keyEquivalent: "")
        spelling.target = scratchpad
        edit.addItem(spelling)
        editItem.submenu = edit
        main.addItem(editItem)

        NSApp.mainMenu = main

        // Belt-and-suspenders: menu key equivalents can still miss in
        // LSUIElement apps, so handle the standard edit shortcuts directly,
        // sending to the first responder. Falls through when unhandled.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  let key = event.charactersIgnoringModifiers?.lowercased() else { return event }
            let action: Selector?
            switch key {
            case "v": action = #selector(NSText.paste(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "x": action = #selector(NSText.cut(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = Selector(("undo:"))
            default: action = nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: nil) { return nil }
            return event
        }
    }

    @objc func openSettings() {
        templates.cancel("Form canceled.")
        // Only seed defaults when there's no file yet — never overwrite a
        // broken settings.json the user is about to fix (that's their typo'd
        // API key / dictionary, don't discard it).
        if !FileManager.default.fileExists(atPath: store.url.path) {
            try? store.save(store.load())
        }
        NSWorkspace.shared.open(store.url)
    }

    @objc func updateClicked() { updater.menuItemClicked() }
    @objc func checkForUpdates() { updater.check(manual: true) }

    @objc func reportIssue() {
        NSWorkspace.shared.open(URL(string: "https://github.com/wannabeepolymath/parla/issues/new")!)
    }

    @objc func openPrivacyPane(_ sender: NSMenuItem) {
        guard let pane = sender.representedObject as? String,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
        else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Single-instance lock. A second launch would install a second CGEventTap and
/// a second status item, and both would fire on every fn press. flock is
/// released by the kernel when the holder dies, so a crash leaves nothing to
/// clean up — no stale PID file to reason about. The fd is deliberately never
/// closed: it must hold for the process lifetime. false ⇒ someone else has it.
func claimSingleInstanceLock() -> Bool {
    let path = NSTemporaryDirectory() + "parla.lock"
    let fd = open(path, O_CREAT | O_WRONLY, 0o644)
    guard fd >= 0 else { return true } // can't lock ⇒ never block a legitimate launch
    return flock(fd, LOCK_EX | LOCK_NB) == 0
}

/// Send NSLog to ~/Library/Logs/Parla.log. NSLog is the app's only diagnostics,
/// and the unified log stores every line of it as `<private>` — so "it stopped
/// working overnight" left nothing behind to read. NSLog also writes to stderr
/// whenever stderr is a file, which makes this one redirect the whole feature:
/// every existing call site lands in the file, timestamped, with no new API.
/// Under `swift run` stderr is the terminal and is left alone.
func logToFile() {
    guard isatty(STDERR_FILENO) == 0 else { return }
    let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Parla.log")
    // ponytail: one previous file, checked at launch only. whisper prints a
    // page per model load, so this is weeks, not years; size it if that bites.
    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 5_000_000 {
        let old = url.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
    }
    // open + dup2, not freopen: a failed freopen has already closed stderr, and
    // the next file the app opens would inherit fd 2 and collect NSLog's output.
    let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard fd >= 0 else { return }
    dup2(fd, STDERR_FILENO)
    close(fd)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
guard claimSingleInstanceLock() else {
    // Menu-bar app with no windows: dying silently here looks like a failed
    // launch, so say why before exiting.
    app.activate(ignoringOtherApps: true) // accessory app: the alert would open behind
    let alert = NSAlert()
    alert.messageText = "Parla is already running"
    alert.informativeText = "Look for the microphone icon in the menu bar."
    alert.runModal()
    exit(1)
}
logToFile()
NSLog("%@", "Parla started \(AppDelegate.appVersion ?? "dev") (build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))")
let delegate = AppDelegate()
app.delegate = delegate
app.run()

/// Only an actually successful restart owns a release receipt. An updater
/// failure before claim cannot release somebody else's reservation; repeated
/// failure notifications retire this same acquired set at most once.
@MainActor final class ImportRestartReservation {
    private var releases:[() -> Void] = []
    var isHeld:Bool {!releases.isEmpty}
    func retain(_ acquired:[() -> Void]) {precondition(!isHeld); releases = acquired}
    func release() {
        let acquired = releases; releases = []
        for release in acquired.reversed() {release()}
    }
}

/// Lane 03: start and stop a note from the shortcut, menu bar or pill. It drives the meeting
/// controller only through `startNote`/`stopNote` and its events, and paints the note pill.
@MainActor final class NoteControls {
    typealias Choice = MeetingHubController.SourceChoice
    struct Port {
        let start: (Choice, UUID?) -> UUID?
        let stop: () -> Void
        /// The controller is capturing (a start made elsewhere, such as the Notes page, counts).
        let recording: () -> Bool
        /// The controller has outstanding work, so a start would be refused.
        let busy: () -> Bool
        let choice: () -> Choice
        let message: () -> String?
        let applications: () -> [MeetingHubController.ApplicationSnapshot]
        @MainActor static func live(_ hub: MeetingHubController) -> Port {
            .init(start: { hub.startNote(source: $0, continuing: $1) }, stop: { hub.stopNote() },
                  recording: { hub.model.stoppingAvailable }, busy: { hub.model.busy }, choice: { hub.sourceChoice },
                  message: { hub.model.message }, applications: { hub.discoverApplications().filter(\.valid) })
        }
    }
    private let store: SettingsStore, port: Port
    private var subscriptions: [AnyCancellable] = []
    /// An app's audio was refused while the controller still had work; the mic fallback waits for it to retire.
    private var pendingFallback: String?
    /// Shows "Everyone in this meeting knows it's being recorded" with Record and Cancel (S1: first start only).
    var acknowledge: (@escaping (Bool) -> Void) -> Void = { $0(false) }
    var show: (HUDState) -> Void = { _ in }
    var hide: () -> Void = {}
    /// Monotonic, display only.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// The note this pill is showing as recording; nil once it stops.
    private(set) var note: UUID? { didSet { if (note == nil) != (oldValue == nil) { retime() } } }
    private(set) var lastSaved: UUID?
    private var since: TimeInterval?, sources = "", notice: (text: String, until: TimeInterval)?
    private var timer: Timer?
    init(store: SettingsStore, port: Port) { self.store = store; self.port = port }

    /// Lane 02's signals: note events, the active note going away, and the controller going idle.
    func bind(_ hub: MeetingHubController) {
        hub.onNoteEvent = { [weak self] event in MainActor.assumeIsolated { self?.handle(event) } }
        subscriptions = [
            hub.$activeNote.sink { [weak self] value in if value == nil { MainActor.assumeIsolated { self?.ended() } } },
            // Published in willSet, from inside the controller's own update: act on the next turn.
            hub.$model.map(\.busy).removeDuplicates().filter { !$0 }.sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.controllerIdle() }
            },
        ]
    }

    var recording: Bool { note != nil || port.recording() }

    func toggle() {
        if recording { stop(); return }
        pendingFallback = nil
        guard store.load().notesAcknowledgedAt == nil else { begin(); return }
        acknowledge { [weak self] accepted in
            guard let self, accepted else { return }
            var settings = self.store.load(); settings.notesAcknowledgedAt = Date()
            _ = try? self.store.save(settings) // a failed save only means the next start asks again
            self.begin()
        }
    }

    /// The user's Stop (shortcut, menu or pill). It also cancels a mic fallback waiting for a refused app to retire.
    func stop() { pendingFallback = nil; port.stop() }

    /// S3: dictation is refused while a note records, and the note pill stays.
    func refuseDictation() -> Bool {
        guard recording else { return false }
        say("Dictation is off while a note is recording."); return true
    }

    func handle(_ event: MeetingHubController.NoteEvent) {
        switch event {
        case .started(let id, _):
            pendingFallback = nil // a new recording (from anywhere) replaces any deferred fallback
            note = id; since = now(); sources = Self.label(port.choice()); render()
        case .stopped(let id, let reason):
            note = nil; lastSaved = id
            switch reason {
            case .frameCeiling, .slotExhaustion: // S4: one store's limit; continue in a linked note, no new acknowledgement
                if resume(port.choice(), after: id) { say("Recording limit reached. Continuing in a new note.") }
                else { show(.noteNotice("Recording stopped at its limit. Saved.")) }
            // ponytail: .headroom is the only space-shaped reason; no store path sets it yet, so this rarely shows.
            case .headroom: show(.noteNotice("Disk is full. Recording stopped. Saved."))
            default: show(.noteSaved(title: ""))
            }
        case .sourceLost(let id, let label):
            // Already saved. Continue with the mic alone; the remembered source is untouched.
            if resume(.microphone, after: id) { say("\(label) audio stopped. Continuing with your mic in a new note.") }
        case .sourceRefused(let label):
            if resume(.microphone, after: nil) { say(Self.refused(label)) }
            else if port.busy() { pendingFallback = label } // a refused capture is still retiring
            else { show(.noteNotice(port.message() ?? Self.cannotStart)) }
        }
    }

    /// The controller finished its work: one try at a deferred mic fallback.
    func controllerIdle() {
        guard let label = pendingFallback else { return }
        pendingFallback = nil
        guard !recording else { return }
        if resume(.microphone, after: nil) { say(Self.refused(label)) }
        else { show(.noteNotice(port.message() ?? Self.cannotStart)) }
    }

    /// The controller dropped its active note. A start that never captured leaves no note: say why.
    func ended() {
        guard note != nil else { return }
        let captured = since != nil
        note = nil
        if captured { hide() } else { show(.noteNotice(port.message() ?? Self.cannotStart)) }
    }

    func tick() { render() }

    private static let cannotStart = "Recording can't start right now. Try again in a moment."
    private static func refused(_ label: String) -> String { "Parla can't record \(label)'s audio. Recording your mic only." }
    private static func label(_ choice: Choice) -> String {
        if case .selectedApplication(let app) = choice { return "Mic and \(app.label)" }
        return "Mic"
    }

    private func begin() {
        var choice = Choice.microphone, fallback: String?
        if case .application(let bundleID, let label) = store.load().notesSource {
            // Remembered, never guessed: the same app if it is running, else the mic alone.
            if let app = port.applications().first(where: { $0.bundleID == bundleID }) { choice = .selectedApplication(app) }
            else { fallback = "\(label) isn't running. Recording your mic only." }
        }
        guard resume(choice, after: nil) else { show(.noteNotice(port.message() ?? Self.cannotStart)); return }
        if let fallback { say(fallback) } else { render() }
    }

    private func resume(_ choice: Choice, after previous: UUID?) -> Bool {
        guard let id = port.start(choice, previous) else { return false }
        note = id; since = nil; notice = nil; return true
    }

    private func say(_ text: String) {
        guard note != nil else { show(.noteNotice(text)); return }
        notice = (text, now() + 6); render()
    }

    private func render() {
        guard note != nil else { return }
        if let notice, now() < notice.until { show(.noteNotice(notice.text)); return }
        notice = nil
        // Waiting for an earlier note's processing to let go reads "Starting".
        show(.noteRecording(elapsed: since.map { now() - $0 } ?? 0, sources: since == nil ? HUD.noteStarting : sources))
    }

    private func retime() {
        timer?.invalidate(); timer = nil
        guard note != nil else { return }
        // The run loop retains the timer, never the controls: a timer whose controls are gone stops itself.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated { if let self { self.tick() } else { timer.invalidate() } }
        }
    }
}
