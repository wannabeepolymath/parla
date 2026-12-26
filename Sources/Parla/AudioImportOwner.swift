import AppKit
import Combine
import ParlaCore

/// Main-thread review owner, created by the app before its lazy Hub. Execution
/// and publication have separate lifetimes; finishing an operation grants nothing.
final class AudioImportOwner: ObservableObject {
    var savedImports: SavedAudioImportOwner?
    enum Mode { case raw, experimentalTimed }
    struct Configuration: Equatable {
        let request: RecognitionRequest
        let safeStart: Bool
        let consent: UUID?
        init(_ settings: Settings) {
            request = RecognitionRequest(settings: settings)
            safeStart = settings.nativePreparationSafeStartEnabled; consent = settings.nativePreparationConsent
        }
    }
    final class Job: @unchecked Sendable {
        let operation: PendingOperation
        let source: FileImportSource
        let configuration: Configuration
        let mode: Mode
        let selectionEpoch: UUID, preparationEpoch: UUID?
        let resultID = UUID()
        private let lock = NSLock()
        private var revoked = false
        var current: Bool { lock.withLock { !revoked } }
        init(source: FileImportSource, settings: Settings, selectionEpoch: UUID, preparationEpoch: UUID?, diagnostics: DiagnosticStore, mode: Mode = .raw) {
            self.source = source; configuration = Configuration(settings)
            self.mode = mode
            self.selectionEpoch = selectionEpoch; self.preparationEpoch = preparationEpoch
            operation = PendingOperation(name: "Audio import", origin: .fileImport, diagnostics: diagnostics)
            operation.diagnostics?.recognition(request: configuration.request)
            operation.diagnostics?.disposition(.previewOnly, delivery: .notAttempted)
        }
        func revoke() {
            lock.withLock { revoked = true }
            source.cancel(); operation.revoke(); operation.requestAbort()
        }
        func authorize(_ store: SettingsStore) -> Bool {
            guard current, !operation.shouldAbort,
                  let saved = try? store.savedRetrySnapshot(), Configuration(saved) == configuration,
                  !saved.recognitionConfigurationInvalid, !RecognitionRequest(settings: saved).selection.engine.blocksLocalOnlyWork else { revoke(); return false }
            return true
        }
    }
    struct Completed {
        let raw: String
        let sourceInfo: ImportedAudio.SourceFacts
        var segments: RecognitionSegments? = nil
        var recognition: RecognitionFinalResult? = nil
    }
    struct Review {
        let job: Job
        let entry: HistoryEntry
        let sourceInfo: ImportedAudio.SourceFacts
        let segments: RecognitionSegments?
        /// Same lifetime as `segments`: dropped with the review on invalidate.
        var recognition: RecognitionFinalResult? = nil
        var saved = false, saveFailed = false
    }
    @Published private(set) var source: FileImportSource?
    @Published private(set) var review: Review?
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    private(set) var job: Job?
    private var observed: Configuration?
    private var observer: NSObjectProtocol?
    private var privacyObservers: [(NotificationCenter, NSObjectProtocol)] = []
    var clock: () -> Date = Date.init
    var sourceAccess = FileImportSource.Access()
    var security: () -> Bool = { AppDelegate.automationSecureEvidence() }
    var publication: (@escaping () -> Void) -> Void = { $0() }

    /// Saved imports store raw text only (see the feature doc), so the Save path never times.
    static let keepDetail = "Saves the chosen file, then transcribes it without timestamps"
    static let timestampsNeedLanguage = "Timestamps need a chosen language. Choose one in General, or transcribe without timestamps."
    /// Why a page control can't succeed for this file or these settings; nil when it can. The refusals in
    /// `start` and `takeSourceForSaved` stay as defence in depth.
    static func timestampsUnavailable(_ format: ImportedAudio.SourceFormat, settings: Settings) -> String? {
        guard format == .wav else { return "Timestamps need a 16 kHz mono WAV." }
        guard settings.recognitionEngine == .whisper else { return "Timestamps need Whisper." }
        let request = RecognitionRequest(settings: settings)
        guard request.language == nil, !ModelCatalog.isEnglishOnly(path: request.modelPath) else { return nil }
        // Legacy settings let a renamed English-only model decode English on Auto-detect. Only loading
        // a file outside the model directory tells, so `AudioImportExecution` decides that one case.
        if RecognitionFactory.ownedModel(path: request.modelPath) == nil, request.loadedModelRefusal(.englishOnly) == nil { return nil }
        return timestampsNeedLanguage
    }
    static func keepUnavailable(_ format: ImportedAudio.SourceFormat?) -> String? {
        format == .m4a || format == .mp3 ? "M4A and MP3 files can’t be kept yet." : nil
    }
    func notice(_ text: String) { message = text }
    /// Screen lock, a switched-out user session and sleep close a retained transcript and chosen
    /// file in both owners, as a password field does. Public notifications; no entitlement.
    func observeLockAndSleep(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
                             distributed: NotificationCenter = DistributedNotificationCenter.default(),
                             also: @escaping () -> Void = {}) {
        let close: (Notification) -> Void = { [weak self] _ in self?.invalidate("Import canceled because your Mac locked or went to sleep."); also() }
        privacyObservers = [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification].map {
            (workspace, workspace.addObserver(forName: $0, object: nil, queue: .main, using: close))
        } + [(distributed, distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: close))]
    }
    func bind(_ store: SettingsStore) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observeSaved(store)
        observer = NotificationCenter.default.addObserver(forName: SettingsStore.configurationDidChange, object: store, queue: .main) { [weak self, weak store] _ in
            guard let store else { return }
            // Observe saved changes on the existing main UI executor.
            self?.observeSaved(store)
        }
    }
    func observeSaved(_ store: SettingsStore) {
        guard let saved = try? store.savedRetrySnapshot() else {
            invalidate("Fix settings.json, then try again."); observed = nil; return
        }
        observe(saved)
    }
    @discardableResult func observe(_ settings: Settings) -> Bool {
        savedImports?.observe(settings)
        let current = Configuration(settings)
        let engine = current.request.selection.engine
        guard !engine.blocksLocalOnlyWork else {
            let reason = engine == .cloud ? "File import uses a local speech engine. Choose Whisper, Apple Speech or Parakeet in General." : "Choose a speech engine in General, then try again."
            settingsChanged(current.request.languageRefusal?.description ?? reason)
            observed = nil
            return false
        }
        if let observed, observed != current { settingsChanged() }
        if let job, job.configuration != current { settingsChanged() }
        observed = current
        return true
    }
    func select(_ url: URL) {
        guard !busy else { message = "Wait for the current import to finish."; return }
        invalidate(nil)
        do { source = try FileImportSource(url: url, access: sourceAccess); message = "Ready to transcribe." }
        catch { message = Self.failure(error) }
    }
    func start(settings: Settings, selectionEpoch: UUID, preparationEpoch: UUID?, diagnostics: DiagnosticStore, mode: Mode = .raw) -> Job? {
        guard !busy, let source else { message = "Choose a WAV, MOV, M4A or MP3 file first."; return nil }
        guard mode != .experimentalTimed || source.format == .wav else {
            message = "Timestamps need a 16 kHz mono WAV. Use Transcribe for this file."
            return nil // Keep the untouched selection available for explicit raw Start.
        }
        if mode == .experimentalTimed, let reason = Self.timestampsUnavailable(source.format, settings: settings) { message = reason; return nil }
        let job = Job(source: source, settings: settings, selectionEpoch: selectionEpoch, preparationEpoch: preparationEpoch, diagnostics: diagnostics, mode: mode)
        self.source = nil; self.job = job; review = nil; busy = true
        message = "Transcribing…"
        return job
    }
    func complete(_ job: Job, result: Result<Completed, Error>) {
        guard self.job === job else { return }
        busy = false
        let completedAt = clock()
        publication { [weak self] in
            guard let self, self.job === job, job.current, !job.operation.shouldAbort else { return }
            switch result {
            case .success(let completed):
                var metrics = PipelineMetrics(); metrics.model = job.configuration.request.metricLabel
                let timing = job.mode == .experimentalTimed && completed.sourceInfo.profile == .wavPCM && completed.sourceInfo.origin == .strictPCM16k
                    && completed.segments?.sourceSampleCount == completed.sourceInfo.sourceFrames ? completed.segments : nil
                self.review = Review(job: job, entry: HistoryEntry(id: job.resultID, date: completedAt, raw: completed.raw, metrics: metrics), sourceInfo: completed.sourceInfo, segments: timing, recognition: completed.recognition)
                self.message = job.mode == .experimentalTimed && timing == nil
                    ? "Transcript ready. Timestamps aren’t available for this file."
                    : "Transcript ready."
            case .failure(let error): self.message = Self.failure(error)
            }
        }
    }
    func takeSourceForSaved() -> FileImportSource? {
        guard !busy, let selected = source else { return nil }
        // Saved imports re-validate container structure; compressed sources are transcribe-only in v1.
        guard selected.format == .wav || selected.format == .mov else {
            message = "M4A and MP3 files can’t be kept yet. Use Transcribe for this file."; return nil
        }
        source = nil; invalidate(nil); return selected
    }
    func invalidate(_ message: String? = "Discarded.") {
        savedImports?.invalidate(message)
        let previous = job
        review = nil; source?.cancel(); source = nil
        previous?.revoke()
        if !busy { job = nil }
        self.message = message
    }
    /// A speech-settings change stales a job or transcript, not a chosen file that
    /// hasn't been read: Start freezes whatever settings are saved then.
    func settingsChanged(_ reason: String? = nil) {
        guard source != nil else { invalidate(reason ?? "Speech settings changed. Choose the file again."); return }
        savedImports?.invalidate(reason); message = reason ?? "Speech settings changed. Ready to transcribe."
    }
    func preparationChanged(_ epoch: UUID?) {
        savedImports?.preparationChanged(epoch)
        if let job, job.configuration.request.selection.engine == .whisper, job.preparationEpoch != epoch {
            invalidate("Speech settings changed. Choose the file again.")
        }
    }
    /// Existing probes only, before the interpreter rejects stale operations.
    func observe(_ event: DictationSession.Event) {
        switch event {
        case .focusSampled(_, .secure), .cleanReady(_, _, _, _, .secure, _), .resultUnavailable(_, .secure):
            invalidate("Import canceled because a password field was active.")
        case .transcribed(_, _, let probe) where probe.focus == .secure:
            invalidate("Import canceled because a password field was active.")
        case .transformReady(_, _, let probe, _, _) where probe.focus == .secure:
            invalidate("Import canceled because a password field was active.")
        default: break
        }
    }
    func boundaryIsSafe() -> Bool {
        if security() { invalidate("Import canceled because a password field was active."); return false }
        return true
    }
    func copy(using write: (String) -> Void) {
        guard let review, review.job.current else { return }; write(review.entry.raw)
    }
    func save(settings: Settings, history: HistoryStore) {
        guard var review, review.job.current, !review.saved else { return }
        guard settings.historyEnabled else { message = "History is off. Turn it on to save."; return }
        guard history.reload(countLimit: settings.historyTextCount), !history.loadBlocked else {
            review.saveFailed = true; self.review = review; message = "History couldn’t load. Try again from History."; return
        }
        review.saved = history.appendReviewed(review.entry); review.saveFailed = !review.saved
        self.review = review
        message = review.saved ? "Saved to history." : "Couldn’t save to history. Try again."
    }
    static func failure(_ error: Error) -> String {
        if let error = error as? DictationLanguageRefusal { return error.description }
        if let error = error as? ImportedAudio.Failure { return error.message }
        if let error = error as? ImportedWAV.Failure { return error.message }
        if let error = error as? ImportedCompressedAudio.Failure { return error.message }
        if let error = error as? ImportedPCMMOV.Failure {
            switch error {
            case .canceled: return "Import canceled."
            case .encodedLimit, .duration: return "MOV files must be under 10 minutes and 20 MB."
            default: return "This MOV’s audio format isn’t supported. Convert it to a WAV first."
            }
        }
        if let error = error as? FileImportSource.Failure { return error.message }
        if let error = error as? PreparationRefusal { return error.description }
        if let error = error as? ParakeetInstallationRefusal { return error.message }
        if let error = error as? AppleSpeechRefusal { return error.message }
        // RecordingStore.Failure is used by the shared batch, never raw OS errors.
        if let error = error as? RecordingStore.Failure { return error.message }
        return "Couldn’t finish. Choose the file again to retry."
    }
    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        for (center, token) in privacyObservers { center.removeObserver(token) }
        source?.cancel(); job?.revoke()
    }
}

/// The same queue/admission bridge is used by AppDelegate and native-bottom tests.
@MainActor enum AudioImportExecution {
    private final class Completion { var result: Result<AudioImportOwner.Completed, Error> = .failure(CancellationError()) }
    nonisolated static func validateSource(_ info: ImportedAudio.SourceInfo, mode: AudioImportOwner.Mode) throws {
        try validateSource(.wav(info), mode: mode)
    }
    nonisolated static func validateSource(_ info: ImportedAudio.SourceFacts, mode: AudioImportOwner.Mode) throws {
        // Only strict PCM WAV is timed. This also refuses compressed sources (systemCompressedConversion),
        // whose encoder delay and priming are not mapped.
        guard mode != .experimentalTimed || (info.profile == .wavPCM && info.origin == .strictPCM16k) else {
            throw RecordingStore.Failure("Timestamps need a 16 kHz mono WAV. Use Transcribe for this file.")
        }
    }
    static func enqueue(previous: Task<Void, Never>?, admission: LocalCleanupAdmission,
                        job: AudioImportOwner.Job, store: SettingsStore,
                        enter: @escaping () async throws -> Void = {},
                        load: @escaping (RecognitionRequest) async throws -> RecognitionHandle,
                        done: @escaping (Result<AudioImportOwner.Completed, Error>) -> Void) -> Task<Void, Never>? {
        guard admission.admit(job.operation, audioImport: true) else {
            job.revoke(); job.operation.finish(); done(.failure(CancellationError())); return nil
        }
        let completion = Completion()
        return PendingOperationQueue.enqueue(previous: previous, operation: job.operation, completes: true, work: {
            let result: Result<AudioImportOwner.Completed, Error>
            do {
                guard job.mode != .experimentalTimed || job.source.format == .wav else {
                    throw RecordingStore.Failure("Timestamps need a 16 kHz mono WAV. Use Transcribe for this file.")
                }
                var sourceInfo: ImportedAudio.SourceFacts?
                let recognition = try await FileRecognitionBatch.runResult(request: job.configuration.request, operation: job.operation,
                    samples: {
                        let decoded = try job.source.samples(canceled: { !job.current || job.operation.shouldAbort })
                        try validateSource(decoded.transientSourceInfo, mode: job.mode)
                        sourceInfo = decoded.transientSourceInfo
                        return decoded.samples
                    },
                    validate: { guard job.current else { throw CancellationError() } }, active: { job.current },
                    authorize: { job.authorize(store) }, rawOnly: true, timed: job.mode == .experimentalTimed, enter: enter, load: { request in
                        let handle = try await load(request)
                        guard job.mode != .experimentalTimed || request.language != nil || handle.client.capabilities.modelLanguages != .multilingual else {
                            throw RecordingStore.Failure(AudioImportOwner.timestampsNeedLanguage)
                        }
                        return handle
                    })
                guard let sourceInfo else { throw CancellationError() }
                result = .success(AudioImportOwner.Completed(raw: recognition.raw, sourceInfo: sourceInfo, segments: recognition.segments,
                                                             recognition: recognition.recognition))
            } catch { result = .failure(error) }
            await MainActor.run { completion.result = result }
        }, finished: {
            // Includes cancel-before-dequeue and all throws. Never close a borrowed reader early.
            job.source.cancel()
            await MainActor.run {
                admission.exited(job.operation)
                done(job.current && !job.operation.shouldAbort ? completion.result : .failure(CancellationError()))
            }
        })
    }
}
