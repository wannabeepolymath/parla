import Combine
import Foundation
import ParlaCore

/// App and tests call this same binder. Construction/binding have no service queries.
@MainActor final class MeetingHubController: ObservableObject {
    enum Permission: Equatable { case authorized, undetermined, denied }
    enum SourceChoice: Equatable {
        case microphone
        case selectedApplication(ApplicationSnapshot)
    }
    struct ApplicationSnapshot: Equatable {
        let selectionID: UUID, revision: UUID
        let pid: Int32, launchNanoseconds: Int64
        let bundleID: String, bundlePath: String, executablePath: String, label: String
        private static func text(_ value: String, cap: Int) -> Bool {
            !value.isEmpty && value.utf8.count <= cap && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        var valid: Bool {
            pid > 0 && launchNanoseconds > 0 && Self.text(bundleID,cap:256) && Self.text(label,cap:128) &&
            Self.text(bundlePath,cap:4_096) && Self.text(executablePath,cap:4_096) &&
            bundlePath.hasPrefix("/") && executablePath.hasPrefix("/")
        }
        // Swift String equality normalizes Unicode; source authority requires the original bytes.
        static func == (lhs: Self,rhs: Self) -> Bool {
            lhs.selectionID == rhs.selectionID && lhs.revision == rhs.revision && lhs.pid == rhs.pid &&
            lhs.launchNanoseconds == rhs.launchNanoseconds && lhs.bundleID.utf8.elementsEqual(rhs.bundleID.utf8) &&
            lhs.bundlePath.utf8.elementsEqual(rhs.bundlePath.utf8) && lhs.executablePath.utf8.elementsEqual(rhs.executablePath.utf8) &&
            lhs.label.utf8.elementsEqual(rhs.label.utf8)
        }
    }
    enum ApplicationCapability: Equatable { case unavailable, injectedContractOnly, production }
    enum ApplicationPurpose: Equatable {
        case injectedRecordingContract, audioAccessAttemptContract
        var mode: ApplicationAudioMode {
            switch self { case .injectedRecordingContract: return .retainedRecording; case .audioAccessAttemptContract: return .accessAttempt }
        }
    }
    struct StartChallenge: Equatable {
        let id: UUID, lifetime: UUID, ownerEpoch: UUID, sourceRevision: UUID
        let snapshot: ApplicationSnapshot, purpose: ApplicationPurpose
        fileprivate init(lifetime: UUID,ownerEpoch: UUID,sourceRevision: UUID,snapshot: ApplicationSnapshot,purpose: ApplicationPurpose) {
            id = UUID(); self.lifetime = lifetime; self.ownerEpoch = ownerEpoch
            self.sourceRevision = sourceRevision; self.snapshot = snapshot; self.purpose = purpose
        }
    }
    struct ApplicationStartConsent: Equatable {
        let challenge: StartChallenge, startIntent: UUID, session: UUID, source: UUID, captureEpoch: UUID
        let sourceGeneration: UInt64
        fileprivate init(challenge: StartChallenge,intent: UUID) {
            self.challenge = challenge; startIntent = intent; session = UUID(); source = UUID(); captureEpoch = UUID(); sourceGeneration = 1
        }
    }
    /// One cached observation binds Core's key to the complete consumed app authority.
    struct ApplicationAccessObservation: Equatable {
        let consent: ApplicationStartConsent, outcome: ApplicationAudioAccessOutcome
    }
    struct ApplicationAttempt {
        let consent: ApplicationStartConsent, owner: UUID, segment: UUID, nonce: UUID
        let receiveAccessOutcome: @MainActor (ApplicationAudioAccessOutcome) -> Void
        var mode: ApplicationAudioMode { consent.challenge.purpose.mode }
        var binding: SelectedApplicationBinding {
            let s = consent.challenge.snapshot
            return .init(selection:s.selectionID,source:consent.source,sourceGeneration:consent.sourceGeneration,captureEpoch:consent.captureEpoch,
                pid:s.pid,launchNanoseconds:s.launchNanoseconds,bundleID:s.bundleID,bundlePath:s.bundlePath,executablePath:s.executablePath,label:s.label)
        }
    }
    enum ApplicationFactoryResult { case unavailable, injected(MeetingSessionOwner.SingleSourceStreamPort) }
    // Cached contract observations only. Neither .actual nor owner.recording proves OS permission.
    enum ApplicationState: Equatable {
        case unavailable, needsConsent, refusedBeforeStart, injectedRecording, actualAttemptOwned, retiring, retiredPermissionUnknown, heldOrUnavailable
    }
    struct Dependencies {
        let captureCapability: Bool
        let makeStore: (URL) -> MeetingSessionStore
        /// The folder above `notes/`, and the pre-notes single meeting slot (adopted once as a note).
        let libraryRoot: URL, legacyRoot: URL?
        var library: NoteLibrary { NoteLibrary(root:libraryRoot,legacyRecordingRoot:legacyRoot) }
        let microphone: (AudioRecorder.MeetingInput) -> MeetingSessionOwner.MicrophoneStreamPort
        let resolveInput: (String?) throws -> AudioRecorder.MeetingInput
        let authorization: () -> Permission
        let requestAccess: (@escaping (Bool) -> Void) -> Void
        let openPrivacy: () -> Void
        let settings: () throws -> Settings
        let settingsObject: SettingsStore
        let selectionEpoch: () -> UUID
        let enqueue: MeetingRecognitionExecution.Enqueue
        let diagnostics: DiagnosticStore
        let security: () -> Bool, copy: (String) -> Void
        let wall: () throws -> Int64
        let applicationCapability: ApplicationCapability
        let application: (ApplicationAttempt) -> ApplicationFactoryResult
        init(captureCapability: Bool,makeStore: @escaping (URL) -> MeetingSessionStore,libraryRoot: URL,legacyRoot: URL?,
            microphone: @escaping (AudioRecorder.MeetingInput) -> MeetingSessionOwner.MicrophoneStreamPort,
            resolveInput: @escaping (String?) throws -> AudioRecorder.MeetingInput,authorization: @escaping () -> Permission,
            requestAccess: @escaping (@escaping (Bool) -> Void) -> Void,openPrivacy: @escaping () -> Void,
            settings: @escaping () throws -> Settings,settingsObject: SettingsStore,selectionEpoch: @escaping () -> UUID,
            enqueue: @escaping MeetingRecognitionExecution.Enqueue,diagnostics: DiagnosticStore,
            security: @escaping () -> Bool,copy: @escaping (String) -> Void,wall: @escaping () throws -> Int64,
            applicationCapability: ApplicationCapability = .unavailable,
            application: @escaping (ApplicationAttempt) -> ApplicationFactoryResult = { _ in .unavailable }) {
            self.captureCapability = captureCapability; self.makeStore = makeStore; self.microphone = microphone
            self.libraryRoot = libraryRoot; self.legacyRoot = legacyRoot
            self.resolveInput = resolveInput; self.authorization = authorization; self.requestAccess = requestAccess; self.openPrivacy = openPrivacy
            self.settings = settings; self.settingsObject = settingsObject; self.selectionEpoch = selectionEpoch; self.enqueue = enqueue
            self.diagnostics = diagnostics; self.security = security; self.copy = copy; self.wall = wall
            self.applicationCapability = applicationCapability; self.application = application
        }
    }
    struct RecordingChallenge: Identifiable {
        let id = UUID(), lifetime: UUID, epoch: UUID, revision: UUID
        let source: SourceChoice
    }
    @Published private(set) var recordingChallenge: RecordingChallenge?
    var discoverApplications: () -> [ApplicationSnapshot] = { [] }
    var openApplicationPrivacy: () -> Void = {}
    private enum Kind: Hashable { case metadata, start, stop, transcription, text, delete, expiry, keep }
    private struct Work { let id: UUID, task: Task<Void,Never> }
    private struct Retirement: Equatable { let reservation: UUID, epoch: UUID, success: Bool }
    @Published private(set) var model = HubMeetingModel()
    private var dependencies: Dependencies?, owner: MeetingSessionOwner?, ownerEpoch = UUID()
    private let recognition = MeetingRecognitionExecution()
    private var configurationObserver: NSObjectProtocol?
    private var work: [Kind:Work] = [:]
    private var page = false, pageIntent = UUID(), startIntent: UUID?, batch: MeetingRecognitionExecution.Authority?
    @Published private(set) var sourceChoice = SourceChoice.microphone
    @Published private(set) var applicationState = ApplicationState.unavailable
    @Published private(set) var applicationAccessOutcome: ApplicationAccessObservation?
    /// Capture authority lives for the app run: it changes only at quit or restart, never with the page.
    private var lifetime = UUID(), sourceRevision = UUID(), challenge: StartChallenge?
    private var frozenInput: AudioRecorder.MeetingInput?
    private final class ActiveCapture {
        let intent: UUID, ownerEpoch: UUID, lifetime: UUID, sourceRevision: UUID
        let session: UUID, segment: UUID, epoch: UUID, selection: MeetingSession.Selection
        let consent: ApplicationStartConsent?, port: MeetingSessionOwner.SingleSourceStreamPort
        var microphone: (selection: MeetingSession.Selection,segment: UUID,port: MeetingSessionOwner.SingleSourceStreamPort)?
        var actual: Task<Void,Never>?
        var accessKey: ApplicationAudioAccessKey?, pendingAccessOutcome: ApplicationAudioAccessOutcome?
        var userStopped = false // a user Stop came before any loss evidence: never reported as source loss
        var acceptedAccessOutcome = false
        let nonce: UUID
        init(intent: UUID,ownerEpoch: UUID,lifetime: UUID,sourceRevision: UUID,session: UUID,segment: UUID,epoch: UUID,
             selection: MeetingSession.Selection,consent: ApplicationStartConsent?,port: MeetingSessionOwner.SingleSourceStreamPort,nonce: UUID = UUID()) {
            self.intent = intent; self.ownerEpoch = ownerEpoch; self.lifetime = lifetime; self.sourceRevision = sourceRevision
            self.session = session; self.segment = segment; self.epoch = epoch; self.selection = selection; self.consent = consent; self.port = port; self.nonce = nonce
        }
        func matches(_ selection: MeetingSession.Selection) -> Bool {
            self.selection.instance == selection.instance && self.selection.kind == selection.kind &&
            self.selection.generation == selection.generation && self.selection.label.utf8.elementsEqual(selection.label.utf8)
        }
    }
    private var activeCapture: ActiveCapture?
    private var permission: (id: UUID,intent: UUID,lifetime: UUID)?, permissionWaiters: [CheckedContinuation<Void,Never>] = []
    private var output: UUID?, protection: UUID?, quarantine = false
    private var verifiedText: MeetingSessionOwner.VerifiedText?
    private var deadline: (id: UUID,session: UUID,task: Task<Void,Never>)?
    private var reservation: UUID?, lifecycleDriver: (id: UUID,epoch: UUID,task: Task<Retirement,Never>)?, retirement: Retirement?
    private var appleRevision = UUID(), parakeetRevision = UUID(), whisperRevision: UUID?
    private var appleReady = false, appleLocale: String?, appleRefusal: AppleSpeechRefusal?
    private var parakeetReady = false, parakeetRefusal: ParakeetInstallationRefusal?
    private var lastSavedConfiguration: AudioImportOwner.Configuration?
    private var frozenConfiguration: AudioImportOwner.Configuration?
    /// The note whose store `owner` holds. One store is open at a time; other notes need none.
    private var ownerNote: UUID?, legacyChecked = false, lostSource: String?, failedStart: UUID?
    private var synced: (note: UUID,kept: Bool,expires: Int64?)?, pendingEvents: [NoteEvent] = []
    /// Lane 04: chunks known silent this run (copied from each owner after Stop); notes never queue them.
    private var silentChunks: Set<UUID> = []
    /// Lane 03: the recording stopped because the disk refused a chunk (`.headroom`).
    private var lowSpace = false
    private var housekeeping: Task<Void,Never>?
    /// The note that is recording or being processed.
    @Published private(set) var activeNote: UUID?
    var busy: Bool { activeNote != nil }
    var onNoteChanged: ((UUID) -> Void)?
    /// The Notes page saves its open draft: on leaving the page, closing the window and quitting.
    var saveEdits: () -> Void = {}
    /// Lane 04: transcribe each note after Stop. Off only in tests that pin the explicit Transcribe path.
    var automaticProcessing = true
    /// Lane 07: who writes notes for a route. nil is production (`NoteModels`); tests inject a fake.
    var noteModel: ((Settings) throws -> (model: NoteModel,name: String,windowBytes: Int))?
    /// The queue's notes generation, cancelled with transcription so a recording never waits for a model.
    private var notesTask: Task<NoteDocument,Error>?
    private(set) var regenerating: Set<UUID> = []
    private var playback: MeetingRecognitionExecution.Authority?
    /// Set before the Notes page opens to select a note (the pill's Open).
    @Published var requestedNote: UUID?
    /// The Notes page's Record and Stop go through `NoteControls` (acknowledgement, remembered source, pending
    /// fallback), set by the app. Never `stopAndSave()` directly from the page.
    var noteRecordAction: () -> Void = {}
    var noteStopAction: () -> Void = {}
    var onNoteEvent: ((NoteEvent) -> Void)?
    func bind(_ dependencies: Dependencies) {
        guard self.dependencies == nil else { return }
        self.dependencies = dependencies
        recognition.bind(enqueue:dependencies.enqueue,diagnostics:dependencies.diagnostics)
        model.captureAvailable = dependencies.captureCapability
        configurationObserver = NotificationCenter.default.addObserver(forName:SettingsStore.configurationDidChange,object:dependencies.settingsObject,queue:.main) { [weak self] _ in
            MainActor.assumeIsolated { self?.savedConfigurationChanged() }
        }
    }
    /// Only completion/reply control flow runs after the exact resource task returns.
    /// This observer owns no store, capture, callback, output or permission resource.
    private func launch(_ kind: Kind,_ action: @escaping () async -> Void) {
        guard work[kind] == nil else { return }
        let id = UUID(), task = Task { await action() }
        work[kind] = .init(id:id,task:task)
        Task { [weak self] in
            await task.value
            self?.finished(kind,id)
        }
    }
    private func finished(_ kind: Kind,_ id: UUID) {
        guard work[kind]?.id == id else { return }
        work.removeValue(forKey:kind); publish()
        if kind == .expiry || kind == .transcription { armExpiry() }
        // Events leave after their work is gone, so a handler may start or delete a note at once.
        let events = pendingEvents; pendingEvents.removeAll(); events.forEach { onNoteEvent?($0) }
        processQueue() // lane 04; a handler that just started a recording keeps the controller busy, so it wins
    }
    private func ensureOwner(note: UUID,explicitReentry: Bool = false) throws -> MeetingSessionOwner {
        guard !quarantine,let d = dependencies else { throw MeetingSession.Failure.unavailable }
        if let owner,owner.state != .detached { guard ownerNote == note else { throw MeetingSession.Failure.held }; return owner }
        if owner != nil {
            // Called from inside the caller's own registered work, so one entry is expected.
            guard explicitReentry,reservation == nil,lifecycleDriver == nil,retirement?.success == true,work.count <= 1,permission == nil,output == nil else { throw MeetingSession.Failure.held }
            self.owner = nil; ownerEpoch = UUID(); retirement = nil; applicationAccessOutcome = nil
        }
        return makeOwner(root:try d.library.recordingRoot(note),note:note)
    }
    private func makeOwner(root: URL,note: UUID) -> MeetingSessionOwner {
        let d = dependencies!
        let stream = MeetingSessionOwner.SingleSourceStreamPort(validate:{ [weak self] selection in
            guard let self,let active = self.activeCapture,self.captureCurrent(active) else { return false }
            let port: MeetingSessionOwner.SingleSourceStreamPort
            if active.matches(selection) { port = active.port }
            else if let mic = active.microphone,mic.selection == selection { port = mic.port }
            else { return false }
            let valid = await port.validate(selection)
            return valid && self.activeCapture === active && self.captureCurrent(active)
        },start:{ [weak self] selection,ingress in
            guard let self,let active = self.activeCapture,self.captureCurrent(active),
                  ingress.context.session == active.session,ingress.context.source == selection.instance,
                  ingress.context.sourceGeneration == selection.generation,ingress.context.epoch == active.epoch,
                  ingress.context.ownerGeneration > 0 else { return .init(source:selection.instance,exit:.notStarted) }
            if let mic = active.microphone,mic.selection == selection,ingress.context.segment == mic.segment {
                return mic.port.start(selection,ingress)
            }
            guard active.matches(selection),ingress.context.segment == active.segment else { return .init(source:selection.instance,exit:.notStarted) }
            // Register the exact context BEFORE an injected start may synchronously deliver evidence.
            if let consent = active.consent,consent.challenge.purpose == .audioAccessAttemptContract {
                let s = consent.challenge.snapshot
                let binding = SelectedApplicationBinding(selection:s.selectionID,source:consent.source,sourceGeneration:consent.sourceGeneration,
                    captureEpoch:consent.captureEpoch,pid:s.pid,launchNanoseconds:s.launchNanoseconds,bundleID:s.bundleID,
                    bundlePath:s.bundlePath,executablePath:s.executablePath,label:s.label)
                active.accessKey = .init(binding:binding,context:ingress.context,nonce:active.nonce)
            }
            let producer = active.port.start(selection,ingress)
            switch producer.exit {
            case .actual(let task):
                active.actual = task // retain the ORIGINAL task before accepting the buffered value
                if producer.source != selection.instance { active.accessKey = nil; active.pendingAccessOutcome = nil }
                if let consent = active.consent {
                    self.applicationState = producer.source != selection.instance ? .heldOrUnavailable : self.captureCurrent(active) ?
                        (consent.challenge.purpose == .audioAccessAttemptContract ? .actualAttemptOwned : .injectedRecording) : .retiring
                    let early = active.pendingAccessOutcome; active.pendingAccessOutcome = nil
                    if let early,producer.source == selection.instance { self.receiveAccessOutcome(early,consent:consent,nonce:active.nonce) }
                }
            case .notStarted:
                active.pendingAccessOutcome = nil; active.accessKey = nil // never a native outcome
            }
            return producer
        },requestStop:{ [weak self] in
            // Stop uses the exact retained port even after consent/start authority has been consumed.
            guard let active = self?.activeCapture else { return }; await active.port.requestStop(); await active.microphone?.port.requestStop()
        })
        let value = MeetingSessionOwner(store:d.makeStore(root),singleSource:stream,recognition:recognition.port,wallClock:d.wall,holdEpoch:1)
        value.onChange = { [weak self,weak value] snapshot in
            guard let self,self.owner === value else { return }
            if self.activeCapture?.consent != nil {
                if snapshot.state == .unavailable { self.applicationState = .heldOrUnavailable }
                else if self.applicationState != .heldOrUnavailable && (snapshot.state == .stopping || snapshot.state == .deleting || snapshot.state == .expired) { self.applicationState = .retiring }
            }
            let wasRecording = self.model.state == .recording // admitted and capturing before this change
            self.publish(snapshot); self.syncKeep(snapshot.metadata)
            if snapshot.state == .stopping,self.work[.stop] == nil { self.requestStop(byUser:false) }
            // Lane 03: a chunk refused for space ends the recording; save what was written and report it.
            // A refusal at admission never recorded; it stays a refused start.
            if wasRecording,snapshot.state == .unavailable,snapshot.concern == .headroom,self.activeCapture != nil,!self.lowSpace,self.work[.stop] == nil {
                self.lowSpace = true; self.requestStop(byUser:false)
            }
        }
        owner = value; ownerNote = note; synced = nil; return value
    }
    private func captureCurrent(_ active: ActiveCapture) -> Bool {
        guard activeCapture === active,startCurrent(active.intent),ownerEpoch == active.ownerEpoch,
              lifetime == active.lifetime,sourceRevision == active.sourceRevision,let d = dependencies,d.captureCapability else { return false }
        if let consent = active.consent {
            return d.applicationCapability != .unavailable && applicationCurrent(consent.challenge) && (d.applicationCapability != .production || d.authorization() == .authorized)
        }
        return sourceChoice == .microphone && d.authorization() == .authorized
    }
    private func applicationCurrent(_ value: StartChallenge) -> Bool {
        admits && value.lifetime == lifetime && value.ownerEpoch == ownerEpoch && value.sourceRevision == sourceRevision &&
        sourceChoice == .selectedApplication(value.snapshot) && (dependencies?.applicationCapability != .production || value.purpose == .injectedRecordingContract)
    }
    private func revokeCaptureAuthority(newLifetime: Bool = false) {
        challenge = nil; recordingChallenge = nil; startIntent = nil
        if newLifetime { lifetime = UUID(); sourceRevision = UUID(); applicationAccessOutcome = nil }
        if activeCapture?.consent != nil,applicationState != .heldOrUnavailable { applicationState = .retiring }
    }
    private func captureRetired(_ value: MeetingSessionOwner) {
        guard owner === value,!value.snapshot.pendingStart,!value.snapshot.phaseActive,
              [.idle,.stopped,.detached].contains(value.state) else { return }
        if let active = activeCapture,active.consent != nil { applicationState = active.actual == nil ? .refusedBeforeStart : .retiredPermissionUnknown }
        activeCapture = nil
    }
    @discardableResult func acceptSourceChoice(_ choice: SourceChoice) -> Bool {
        guard startable,reservation == nil,lifecycleDriver == nil,!quarantine,
              owner.map({ [.idle,.stopped,.transcribing,.unavailable].contains($0.state) }) ?? true else { return false }
        if case .selectedApplication(let snapshot) = choice, !snapshot.valid { return false }
        guard choice != sourceChoice else { return true }
        revokeCaptureAuthority(); sourceRevision = UUID(); applicationAccessOutcome = nil; sourceChoice = choice
        if case .selectedApplication = choice,dependencies?.captureCapability == true,dependencies?.applicationCapability != .unavailable {
            applicationState = .needsConsent
        } else { applicationState = .unavailable }
        return true
    }
    func prepareApplicationStart(purpose: ApplicationPurpose = .injectedRecordingContract) -> StartChallenge? {
        challenge = nil
        guard admits,startable,let d = dependencies,d.captureCapability,d.applicationCapability != .unavailable,
              case .selectedApplication(let snapshot) = sourceChoice,snapshot.valid else { return nil }
        let value = StartChallenge(lifetime:lifetime,ownerEpoch:ownerEpoch,sourceRevision:sourceRevision,snapshot:snapshot,purpose:purpose)
        challenge = value; applicationState = .needsConsent; return value
    }
    @discardableResult func confirmApplicationStart(challengeID: UUID,affirmed: Bool,purpose: ApplicationPurpose = .injectedRecordingContract,continuing: UUID? = nil) -> UUID? {
        let pending = challenge; challenge = nil // every reply is single use, including denial and a wrong ID
        guard let pending else { return nil }
        guard affirmed,pending.id == challengeID,pending.purpose == purpose,applicationCurrent(pending),admits,startable,
              let d = dependencies,d.captureCapability,d.applicationCapability != .unavailable else { applicationState = .refusedBeforeStart; return nil }
        guard let note = createNote(continuing:continuing) else { applicationState = .refusedBeforeStart; return nil }
        let processing = yieldProcessing()
        let intent = UUID(), frozen = ApplicationStartConsent(challenge:pending,intent:intent)
        let nonce = UUID()
        let attempt = ApplicationAttempt(consent:frozen,owner:UUID(),segment:UUID(),nonce:nonce,receiveAccessOutcome:{ [weak self] in
            self?.receiveAccessOutcome($0,consent:frozen,nonce:nonce)
        })
        applicationAccessOutcome = nil
        startIntent = intent
        launch(.start) { [weak self] in
            guard let self else { return }
            defer {
                if self.startIntent == intent { self.startIntent = nil }
                if self.activeCapture == nil && self.applicationState == .needsConsent { self.applicationState = .refusedBeforeStart }
                self.abandonUnstarted(note); self.publish()
            }
            do {
                await processing?.value
                guard self.startCurrent(intent),self.applicationCurrent(pending) else { return }
                let value = try await self.switchOwner(to:note,explicitReentry:true)
                await self.settleOldDeadline(session:value.metadata?.session)
                guard self.startCurrent(intent),self.applicationCurrent(pending),self.owner === value else { return }
                try await value.openMetadata()
                guard self.startCurrent(intent),self.applicationCurrent(pending),self.owner === value,value.metadata == nil,
                      d.captureCapability,d.applicationCapability != .unavailable else { return }
                if d.applicationCapability == .production,!self.microphoneAuthorized(d,intent:intent) { return }
                let result = d.application(attempt)
                guard self.startCurrent(intent),self.applicationCurrent(pending),self.owner === value else { return }
                guard case .injected(let port) = result else {
                    self.applicationState = .unavailable; self.pendingEvents.append(.sourceRefused(label:pending.snapshot.label)); return
                }
                let binding = attempt.binding
                let selection = MeetingSession.Selection(instance:binding.source,kind:.selectedApplication,label:binding.label,generation:binding.sourceGeneration)
                let active = ActiveCapture(intent:intent,ownerEpoch:self.ownerEpoch,lifetime:self.lifetime,sourceRevision:self.sourceRevision,
                    session:frozen.session,segment:attempt.segment,epoch:binding.captureEpoch,selection:selection,consent:frozen,port:port,nonce:nonce)
                if d.applicationCapability == .production {
                    let input = try d.resolveInput(try d.settings().inputDeviceUID)
                    active.microphone = (.init(instance:UUID(),kind:.microphone,label:input.label,generation:1),UUID(),d.microphone(input))
                }
                self.activeCapture = active
                guard self.captureCurrent(active) else { self.captureRetired(value); return }
                let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:binding.captureEpoch,mapping:.unknown)
                if let mic = active.microphone {
                    try await value.startSources(owner:attempt.owner,session:frozen.session,selections:[mic.selection,selection],segments:[
                        .init(id:mic.segment,track:0,generation:1,timing:timing,canonicalStart:0),
                        .init(id:attempt.segment,track:1,generation:binding.sourceGeneration,timing:timing,canonicalStart:0)])
                } else {
                    try await value.startSingleSource(owner:attempt.owner,session:frozen.session,selection:selection,
                        segment:.init(id:attempt.segment,track:0,generation:binding.sourceGeneration,timing:timing,canonicalStart:0))
                }
                guard self.captureCurrent(active) else { value.requestStopSaving(); self.requestStop(byUser:false); return }
                self.noteStarted(note); self.armExpiry()
            } catch {
                self.model.message = "Recording couldn't start. Check Microphone and System Audio Recording access."
                self.pendingEvents.append(.sourceRefused(label:pending.snapshot.label)); self.failedStart = note
                self.applicationState = self.activeCapture?.actual == nil && (self.owner?.state ?? .idle) == .idle ? .refusedBeforeStart : .heldOrUnavailable
                if let value = self.owner { self.captureRetired(value) }
                if self.activeCapture != nil { self.requestStop(byUser:false) }
            }
        }
        return note
    }
    /// Bounded synchronous sink. It never awaits the source/owner/writer, nor starts capture.
    private func receiveAccessOutcome(_ outcome: ApplicationAudioAccessOutcome,consent: ApplicationStartConsent,nonce: UUID) {
        guard let active = activeCapture,active.consent == consent,active.intent == consent.startIntent,
              consent.challenge.purpose == .audioAccessAttemptContract,active.nonce == nonce,
              ownerEpoch == active.ownerEpoch,lifetime == active.lifetime,sourceRevision == active.sourceRevision,
              applicationCurrent(consent.challenge),!active.acceptedAccessOutcome,outcome.key == active.accessKey else { return }
        guard active.actual != nil else {
            if active.pendingAccessOutcome == nil { active.pendingAccessOutcome = outcome }
            return
        }
        active.acceptedAccessOutcome = true
        applicationAccessOutcome = .init(consent:consent,outcome:outcome)
        if outcome.disposition == .heldOrUnknownCleanup { applicationState = .heldOrUnavailable }
        // work.start is registered before the factory. Stop waits that admission task;
        // the original producer NEVER awaits Stop, including very early synchronous fake delivery.
        requestStop(byUser:false)
    }
    /// Only exact injected-run loss evidence fences that run; stale receipts cannot affect a successor.
    func applicationSourceInvalidated(_ consent: ApplicationStartConsent) {
        guard activeCapture?.consent == consent else { return }
        lostSource = consent.challenge.snapshot.label
        revokeCaptureAuthority(); sourceRevision = UUID(); applicationAccessOutcome = nil; owner?.requestStopSaving(); requestStop(byUser:false)
    }
    /// App part: capture and processing. The page part (`pageAdmits`) gates only text reads and copy.
    private var admits: Bool { reservation == nil && lifecycleDriver == nil && !quarantine && protection == nil && output == nil }
    private var pageAdmits: Bool { page && admits }
    private var idle: Bool { work.isEmpty && permission == nil }
    /// Recording beats processing: a running transcription is cancelled and settled by the start itself.
    private var startable: Bool { activeCapture == nil && permission == nil && work.keys.allSatisfy { $0 == .transcription } }
    /// Opening the page never stops capture. Pending start dialogs belong to the page and close with it.
    func openPage() {
        challenge = nil; recordingChallenge = nil
        if activeCapture == nil { applicationAccessOutcome = nil } // a finished attempt's cached page observation
        page = true; pageIntent = UUID(); model.message = nil
        loadNote(explicitReentry:true,prime:true)
    }
    /// Startup: adopt the legacy slot, recover notes interrupted by a quit or crash, expire unkept audio,
    /// then load the newest note. It never grants capture authority. Repeats daily while idle.
    func maintainSavedMeeting() {
        loadNote(explicitReentry:false,prime:false,maintenance:true)
        guard housekeeping == nil else { return }
        housekeeping = Task { [weak self] in
            while (try? await Task.sleep(nanoseconds:86_400_000_000_000)) != nil { self?.runHousekeeping() }
        }
    }
    /// Library housekeeping, only when nothing records or is processed.
    func runHousekeeping() { loadNote(explicitReentry:false,prime:false,maintenance:true) }
    /// B3: the active note if one records, else the newest note by `created`, else nothing.
    private func loadNote(explicitReentry: Bool,prime: Bool,maintenance: Bool = false) {
        guard reservation == nil,lifecycleDriver == nil,!busy,work.isEmpty,let d = dependencies else { return }
        launch(.metadata) { [weak self] in
            guard let self else { return }
            do {
                try await self.adoptLegacyRecording(d)
                if maintenance { await self.maintainNotes(d) }
                guard let id = try d.library.list().notes.first?.id else { try await self.release(); self.publish(); return }
                if self.ownerNote != id {
                    if self.owner?.state == .detached,!explicitReentry { throw MeetingSession.Failure.held }
                    try await self.release()
                }
                let value = try self.ensureOwner(note:id,explicitReentry:explicitReentry)
                if let timer = self.deadline, timer.session != value.metadata?.session { timer.task.cancel(); await timer.task.value; if self.deadline?.id == timer.id { self.deadline = nil } }
                try await value.openMetadata(); try await value.evaluateExpiry(deleteID:UUID())
                if prime { try self.recognition.prime(value.metadata?.provenance ?? []) }
                self.armExpiry()
            } catch { self.storageFailure() }
        }
    }
    func retryOpen() { openPage() }
    /// Leaving the page or closing the window ends page concerns only; recording and processing go on.
    func leavePage() {
        saveEdits()
        page = false; pageIntent = UUID(); challenge = nil; recordingChallenge = nil
        verifiedText = nil; owner?.revokeTextReads(); playback?.revoke(); playback = nil; publish()
    }
    func windowClosed() { leavePage() }
    /// Focus loss deliberately has no recording side effect.
    func focusChanged() {}
    func chooseMicrophone() { model.message = "Choose a microphone in General. It applies to the next recording." }
    func openMicrophoneSettings() { dependencies?.openPrivacy() }
    func startAndSave() {
        guard admits,startable,dependencies?.captureCapability == true else { return }
        recordingChallenge = .init(lifetime:lifetime,epoch:ownerEpoch,revision:sourceRevision,source:sourceChoice)
    }
    func confirmRecordingStart(id: UUID,affirmed: Bool) {
        let pending = recordingChallenge; recordingChallenge = nil
        guard let pending,affirmed,pending.id == id,pending.lifetime == lifetime,pending.epoch == ownerEpoch,
              pending.revision == sourceRevision,pending.source == sourceChoice,admits,startable else { return }
        switch sourceChoice {
        case .microphone: startMicrophoneConsented()
        case .selectedApplication:
            guard let challenge = prepareApplicationStart() else { return }
            confirmApplicationStart(challengeID:challenge.id,affirmed:true)
        }
    }
    /// Permission grants never resume recording; a fresh explicit Start and acknowledgment are required.
    private func microphoneAuthorized(_ d: Dependencies,intent: UUID) -> Bool {
        switch d.authorization() {
        case .authorized: return true
        case .denied:
            model.message = "Microphone access is off. Allow it in System Settings, then press Start."; return false
        case .undetermined:
            let id = UUID(), lifetime = self.lifetime
            permission = (id,intent,lifetime)
            d.requestAccess { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self,self.permission?.id == id else { return }
                    if self.lifetime == lifetime,self.reservation == nil {
                        self.model.message = granted ? "Microphone access is on. Press Start recording." : "Microphone access is off. Allow it in System Settings, then press Start."
                    }
                    self.permission = nil
                    let pending = self.permissionWaiters; self.permissionWaiters.removeAll(); pending.forEach { $0.resume() }; self.publish()
                }
            }
            return false
        }
    }
    @discardableResult private func startMicrophoneConsented(continuing: UUID? = nil) -> UUID? {
        guard sourceChoice == .microphone,admits,startable,let d = dependencies else { return nil }
        // Milestone gate precedes authorization, settings and source resolution.
        guard d.captureCapability else { model.message = "Microphone recording is unavailable in this version. Saved meetings remain available."; return nil }
        model.message = nil
        guard let note = createNote(continuing:continuing) else { return nil }
        let processing = yieldProcessing()
        let intent = UUID(); startIntent = intent // synchronous pending fence before the first await
        launch(.start) { [weak self] in
            guard let self else { return }
            defer { if self.startIntent == intent { self.startIntent = nil }; self.abandonUnstarted(note); self.publish() }
            do {
                await processing?.value
                guard self.startCurrent(intent) else { return }
                let value = try await self.switchOwner(to:note,explicitReentry:true)
                await self.settleOldDeadline(session:value.metadata?.session)
                guard self.startCurrent(intent) else { return }
                try await value.openMetadata()
                guard self.startCurrent(intent),value.metadata == nil else { return }
                guard self.microphoneAuthorized(d,intent:intent) else { return }
                let saved = try d.settings(), input = try d.resolveInput(saved.inputDeviceUID)
                guard self.startCurrent(intent),d.authorization() == .authorized else { return }
                self.frozenInput = input; let port = d.microphone(input)
                let source = UUID(), epoch = UUID(), selection = MeetingSession.Selection(instance:source,kind:.microphone,label:input.label,generation:1)
                let timing = MeetingSession.Timing(pts:0,denominator:1,sample:0,rate:16_000,epoch:epoch,mapping:.unknown)
                let session = UUID(), segment = UUID()
                let active = ActiveCapture(intent:intent,ownerEpoch:self.ownerEpoch,lifetime:self.lifetime,sourceRevision:self.sourceRevision,
                    session:session,segment:segment,epoch:epoch,selection:selection,consent:nil,port:port)
                self.activeCapture = active
                try await value.startMicrophone(owner:UUID(),session:session,selection:selection,segment:.init(id:segment,track:0,generation:1,timing:timing,canonicalStart:0))
                guard self.captureCurrent(active) else { value.requestStopSaving(); self.requestStop(byUser:false); return }
                self.noteStarted(note); self.armExpiry()
            } catch {
                self.model.message = "Recording couldn't start."; self.failedStart = note
                if let value = self.owner { self.captureRetired(value) }
                if self.activeCapture != nil { self.requestStop(byUser:false) }
            }
        }
        return note
    }
    private func startCurrent(_ intent: UUID) -> Bool { admits && startIntent == intent }
    /// The user's Stop. If it comes before any loss evidence, the run is never reported as source loss.
    func stopAndSave() {
        if let active = activeCapture,work[.stop] == nil,lostSource == nil { active.userStopped = true }
        requestStop(byUser:true)
    }
    private func requestStop(byUser: Bool) {
        if owner?.state == .recording || owner?.state == .starting { model.message = nil }
        revokeCaptureAuthority(); owner?.requestStopSaving()
        guard work[.stop] == nil else { return }
        let start = work[.start]?.task, note = ownerNote
        launch(.stop) { [weak self] in
            if let start { await start.value }
            defer { // a low-space stop is reported even when the store could not seal it; recovery finishes that note
                if self?.lowSpace == true,let note { self?.lowSpace = false; self?.pendingEvents.append(.stopped(note,reason:.headroom)) }
            }
            do {
                if let value = self?.owner {
                    try await value.finishStopSaving()
                    let userStopped = self?.activeCapture?.userStopped == true
                    self?.captureRetired(value); await self?.noteStopped(value,userStopped:userStopped)
                }
                await self?.settleOldDeadline(session:nil)
                self?.armExpiry()
            } catch {
                if self?.activeCapture?.consent != nil { self?.applicationState = .heldOrUnavailable }
                if self?.activeNote == self?.ownerNote { self?.activeNote = nil } // the note stays `recording`; startup recovery reopens it
                self?.storageFailure()
            }
        }
    }
    func transcribeRemaining() {
        guard admits,idle,let d = dependencies,let value = owner,let metadata = value.metadata,value.state == .stopped,
              !metadata.expired,!metadata.deleting,!metadata.unavailable else { return }
        model.message = nil
        let authority = MeetingRecognitionExecution.Authority(); batch = authority
        let epoch = ownerEpoch, note = ownerNote
        if let note { activeNote = note; updateNote(note) { $0.status = .transcribing } }
        launch(.transcription) { [weak self,value] in
            guard let self else { return }
            defer {
                // Cancelled or finished, the note waits again; the queue (lane 04) then writes its transcript.
                if let note { self.updateNote(note) { if $0.status == .transcribing { $0.status = .saved } }; if self.activeNote == note { self.activeNote = nil } }
            }
            do {
                try await value.evaluateExpiry(deleteID:UUID())
                let step = try self.chunkStep(value,session:metadata.session,epoch:epoch,authority:authority,d)
                let remaining = metadata.chunks.filter { $0.stage == .sealed && !$0.audioRemoved && $0.accepted == nil }
                guard !remaining.isEmpty else { self.model.message = "There is not enough saved audio to transcribe."; return }
                for chunk in remaining { _ = try await step(chunk) }
            } catch let reason as DictationLanguageRefusal { self.model.message = reason.description }
            catch { self.model.message = "Some saved audio has no text yet. Previously saved text is kept." }
            if self.batch === authority { self.batch = nil; self.frozenConfiguration = nil }
            await self.settleOldDeadline(session:nil); self.armExpiry()
        }
    }
    /// Freezes the saved recognition settings for one run. The step transcribes one sealed chunk through the owner
    /// (the per-chunk body shared by Transcribe and note processing) and returns the cues Whisper gave for it.
    private func chunkStep(_ value: MeetingSessionOwner,session: UUID,epoch: UUID,authority: MeetingRecognitionExecution.Authority,
                           _ d: Dependencies) throws -> @MainActor (MeetingSessionStore.ChunkMetadata) async throws -> RecognitionSegments? {
        let config = AudioImportOwner.Configuration(try d.settings()); adoptConfiguration(config); frozenConfiguration = config
        let selection = d.selectionEpoch(), preparation = try preparationEpoch(config.request), intent = UUID()
        return { [weak self] chunk in
            guard let self,self.admits,authority.current,self.ownerEpoch == epoch else { throw CancellationError() }
            try self.recognition.prime(value.metadata?.provenance ?? [])
            let context = MeetingRecognitionExecution.Context(session:session,chunk:chunk.id,generation:chunk.generation,intent:intent,
                configuration:config,selectionEpoch:selection,preparationEpoch:preparation,authority:authority,authorize:{[weak self] in
                    guard let self,self.admits,authority.current,self.ownerEpoch == epoch,
                          (try? AudioImportOwner.Configuration(d.settings())) == config,d.selectionEpoch() == selection,
                          (try? self.preparationEpoch(config.request)) == preparation else { return false }; return true
                })
            let requested = try self.recognition.prepare(context)
            do { try await value.transcribe(chunk:chunk.id,requested:requested) }
            catch { await self.recognition.settled(); throw error }
            let segments = self.recognition.segments(chunk:chunk.id)
            await self.recognition.settled(); return segments
        }
    }
    func cancelTranscription() { batch?.revoke(); notesTask?.cancel(); recognition.requestCancel(); owner?.cancelTranscription() }
    func savedConfigurationChanged() {
        // Output review changes independently of the frozen microphone run.
        pageIntent = UUID(); owner?.revokeTextReads()
        guard let dependencies,let current = try? AudioImportOwner.Configuration(dependencies.settings()) else {
            cancelTranscription(); revokePreparation(.appleSpeech); revokePreparation(.parakeet); revokePreparation(.whisper); return
        }
        adoptConfiguration(current)
        if let frozenConfiguration,current != frozenConfiguration { cancelTranscription() }
    }
    private func adoptConfiguration(_ current: AudioImportOwner.Configuration) {
        defer { lastSavedConfiguration = current }
        guard let old = lastSavedConfiguration,old != current else { return }
        revokePreparation(old.request.selection.engine)
        if old.request.selection.engine != current.request.selection.engine { revokePreparation(current.request.selection.engine) }
    }
    func revokePreparation(_ engine: RecognitionEngine) {
        switch engine { case .appleSpeech: appleReady = false; appleRevision = UUID(); case .parakeet: parakeetReady = false; parakeetRevision = UUID(); case .whisper: whisperRevision = nil; case .cloud, .invalid: break }
        if frozenConfiguration?.request.selection.engine == engine { cancelTranscription() }
    }
    func applePreparationChanged(_ emitted: AppleSpeechSnapshot) {
        let ready = emitted.refusal == nil && (emitted.phase == .ready || (appleReady && emitted.locale == appleLocale && (emitted.phase == .waiting || emitted.phase == .checking)))
        if ready != appleReady || emitted.locale != appleLocale || emitted.refusal != appleRefusal { appleRevision = UUID(); if frozenConfiguration?.request.selection.engine == .appleSpeech { cancelTranscription() } }
        appleReady = ready; appleLocale = emitted.locale; appleRefusal = emitted.refusal
    }
    func parakeetPreparationChanged(_ emitted: ParakeetSnapshot) {
        let ready = emitted.phase == .ready && emitted.refusal == nil
        if ready != parakeetReady || emitted.refusal != parakeetRefusal { parakeetRevision = UUID(); if frozenConfiguration?.request.selection.engine == .parakeet { cancelTranscription() } }
        parakeetReady = ready; parakeetRefusal = emitted.refusal
    }
    func whisperPreparationChanged(_ epoch: UUID?) {
        if whisperRevision != epoch { whisperRevision = epoch; if frozenConfiguration?.request.selection.engine == .whisper { cancelTranscription() } }
    }
    private func preparationEpoch(_ request: RecognitionRequest) throws -> UUID? {
        if let reason = request.languageRefusal { throw reason }
        switch request.selection {
        case .whisper: return whisperRevision
        case .appleSpeech(let locale): guard appleReady,appleLocale == locale,appleRefusal == nil else { throw MeetingSession.Failure.unavailable }; return appleRevision
        case .parakeet: guard parakeetReady,parakeetRefusal == nil else { throw MeetingSession.Failure.unavailable }; return parakeetRevision
        case .cloud, .invalid: throw MeetingSession.Failure.unavailable
        }
    }
    func openSavedText() { readText(copy:false) }
    func copyText() { readText(copy:true) }
    private func readText(copy: Bool) {
        guard pageAdmits,idle,let value = owner,let d = dependencies,d.security() else { return }
        let intent = pageIntent,epoch = ownerEpoch,authority = MeetingRecognitionExecution.Authority(),outputID = copy ? UUID() : nil
        if let outputID { output = outputID } // output operation owns the entire explicit read/copy action
        launch(.text) { [weak self,value] in
            guard let self else { return }
            defer { if let outputID,self.output == outputID { self.output = nil } }
            do {
                let text = try await value.openAcceptedText(authorized:authority.currentClosure)
                guard self.page,self.reservation == nil,self.protection == nil,!self.quarantine,self.output == outputID,
                      self.pageIntent == intent,self.ownerEpoch == epoch,d.security() else { throw CancellationError() }
                self.verifiedText = text
                if copy {
                    let token = try value.beginExplicitOutput(text)
                    do { guard self.page,self.reservation == nil,self.protection == nil,!self.quarantine,d.security(),self.pageIntent == intent else { throw CancellationError() }; d.copy(text.text) }
                    catch { try value.endExplicitOutput(token); throw error }
                    try value.endExplicitOutput(token)
                }
            } catch { self.model.message = "Couldn't open the transcript. Try again in a moment." }
        }
    }
    func deleteConfirmed(session: UUID,intent: UUID) {
        guard admits,owner?.metadata?.session == session,pageIntent == intent,work[.delete] == nil else { return }
        revokeCaptureAuthority(); cancelTranscription(); verifiedText = nil; owner?.revokeTextReads(); cancelDeadline()
        // Admission must settle before intent; producer/consumer joins stay INSIDE owner.delete,
        // after its durable intent. Do not wait a normal Stop before writing delete intent.
        let pending = [work[.start]?.task,work[.metadata]?.task].compactMap { $0 }
        launch(.delete) { [weak self] in
            for task in pending { await task.value }
            do {
                if let value = self?.owner { try await value.delete(id:UUID()); self?.captureRetired(value) }
                await self?.settleOldDeadline(session:nil); try self?.removeLoadedNote(); self?.model.message = "Saved meeting deleted."
            }
            catch { self?.model.message = "Couldn't finish deleting. Try again." }
        }
    }
    var recoveryDeleteConfirmation: UUID? { owner?.canDeleteUnavailableMeetingData == true ? pageIntent : nil }
    func deleteAllMeetingDataConfirmed(intent: UUID) {
        guard admits,idle,pageIntent == intent,let value = owner,value.canDeleteUnavailableMeetingData else { return }
        launch(.delete) { [weak self,value] in
            do { try await value.deleteAllUnavailableMeetingData(); try self?.removeLoadedNote(); self?.model.message = "Saved meeting deleted." }
            catch { self?.model.message = "Couldn't finish deleting. Try again." }
        }
    }
    func keepMeeting(_ keep: Bool) {
        guard admits,idle,let value = owner else { return }
        verifiedText = nil
        launch(.keep) { [weak self,value] in
            do {
                try await value.setKeep(keep)
                await self?.settleOldDeadline(session:nil)
                try await value.evaluateExpiry(deleteID:UUID()); self?.armExpiry()
            } catch { self?.storageFailure() }
        }
    }
    var deleteConfirmation: (session: UUID,intent: UUID)? { owner?.metadata.map { ($0.session,pageIntent) } }
    private func cancelDeadline() { deadline?.task.cancel() }
    private func settleOldDeadline(session: UUID?) async {
        guard let old = deadline,old.session != session else { return }
        old.task.cancel(); await old.task.value
        if deadline?.id == old.id { deadline = nil }
    }
    private func armExpiry() {
        guard let metadata = owner?.metadata,!metadata.deleting,!metadata.kept,work[.transcription] == nil,let d = dependencies,reservation == nil,lifecycleDriver == nil else { return }
        if deadline?.session == metadata.session { return }
        // Never replace a live deadline. Its actual exit is joined first by the metadata/stop action.
        guard deadline == nil else { return }
        do {
            let now = try d.wall(), delta = min(metadata.expires,metadata.rawExpires ?? metadata.expires).subtractingReportingOverflow(now), id = UUID()
            guard now >= metadata.created,!delta.overflow else { throw MeetingSession.Failure.clock }
            let remaining = max(0,delta.partialValue)
            let task = Task { [weak self] in
                do { try await Task.sleep(nanoseconds:UInt64(remaining)) } catch { return }
                guard let self,self.deadline?.id == id,self.reservation == nil,self.lifecycleDriver == nil else { return }
                self.evaluateExpiry()
            }
            deadline = (id,metadata.session,task)
        } catch { storageFailure() }
    }
    private func evaluateExpiry() {
        guard work[.expiry] == nil,let value = owner else { return }
        revokeCaptureAuthority(); cancelTranscription(); value.revokeTextReads()
        launch(.expiry) { [weak self,value] in
            do {
                try await value.evaluateExpiry(deleteID:UUID())
                if value.metadata == nil { self?.captureRetired(value); if self?.activeNote == self?.ownerNote { self?.activeNote = nil } } // the note folder stays
                self?.deadline = nil
            } catch { self?.storageFailure() }
        }
    }
    /// Every note's `recording/` lives under `notes/`; callers refuse export destinations inside these roots.
    var exportProtectedRoots: [URL] {
        guard let d = dependencies else { return [] }
        return [d.libraryRoot.appendingPathComponent("notes",isDirectory:true)] + (d.legacyRoot.map { [$0] } ?? [])
    }
    /// With no note loaded, the legacy slot root is cold-protected as before, through a store that is not
    /// kept. `exportProtectedRoots` covers every note's recording/ either way.
    func withExportProtection<T>(validateDestination: (MeetingSessionStore.Protection?) throws -> Void,perform: () throws -> T) throws -> T {
        guard reservation == nil,lifecycleDriver == nil,work.isEmpty,permission == nil,output == nil,protection == nil,!quarantine,let d = dependencies else { throw MeetingSession.Failure.held }
        let id = UUID(); protection = id // before inert owner/store selection and first clock/primitive
        var cold: MeetingSessionStore?
        defer { if owner?.protectionQuarantined == true || cold?.protectionQuarantined == true { quarantine = true } else if protection == id { protection = nil } }
        let authorized = { self.reservation == nil && self.protection == id }
        if let value = owner { return try value.withExportProtection(operation:id,authorized:authorized,validateDestination:validateDestination,perform:perform) }
        guard let legacy = d.legacyRoot else { try validateDestination(nil); return try perform() }
        let store = d.makeStore(legacy); cold = store
        return try store.withExportProtection(operation:id,authorized:authorized,validateDestination:validateDestination,perform:perform)
    }
    func reserveShutdown() {
        saveEdits()
        guard reservation == nil,lifecycleDriver == nil else { return }; reservation = UUID(); retirement = nil
        housekeeping?.cancel(); housekeeping = nil
        revokeCaptureAuthority(newLifetime:true); pageIntent = UUID(); cancelTranscription(); owner?.revokeTextReads(); owner?.requestStopSaving(); owner?.reserveQuit(); cancelDeadline()
        _ = driver() // retain actual retirement before a synchronous participant can cancel intent
        publish()
    }
    func reserveRestart() -> Bool { guard reservation == nil,lifecycleDriver == nil,protection == nil,output == nil,!quarantine else { return false }; reserveShutdown(); return true }
    private func driver() -> (id: UUID,epoch: UUID,task: Task<Retirement,Never>)? {
        guard let reservation else { return nil }
        if let lifecycleDriver {
            guard lifecycleDriver.id == reservation,lifecycleDriver.epoch == ownerEpoch else { return nil }
            return lifecycleDriver
        }
        guard retirement?.reservation != reservation else { return nil }
        let id = reservation, epoch = ownerEpoch, pending = work.values.map(\.task), timer = deadline?.task
        let task = Task { [self] () -> Retirement in
            for task in pending { await task.value }
            if let timer { await timer.value }
            let current = owner // read after the pending work: a start may have switched to its new note's owner
            if permission != nil { await withCheckedContinuation { permissionWaiters.append($0) } }
            guard !quarantine,protection == nil,output == nil else { return .init(reservation:id,epoch:epoch,success:false) }
            if let current {
                guard await current.beginShutdown() else { return .init(reservation:id,epoch:epoch,success:false) }
                do { try await current.committedDetach(); captureRetired(current) } catch { return .init(reservation:id,epoch:epoch,success:false) }
            }
            return .init(reservation:id,epoch:epoch,success:true)
        }
        let value = (id,epoch,task); lifecycleDriver = value
        Task { [weak self] in
            let result = await task.value
            self?.observeRetirement(result) // receipt only, after the resource driver's actual return
        }
        return value
    }
    private func observeRetirement(_ result: Retirement) {
        guard lifecycleDriver?.id == result.reservation,lifecycleDriver?.epoch == result.epoch else { return }
        lifecycleDriver = nil; deadline = nil
        if result.epoch == ownerEpoch {
            retirement = result
            if !result.success,activeCapture?.consent != nil { applicationState = .heldOrUnavailable }
        }
        publish()
    }
    func drainRestart() async -> Bool {
        guard let intent = reservation else { return false }
        let epoch = ownerEpoch
        if restartReady(intent:intent,epoch:epoch) { return true }
        guard let driver = driver(),driver.id == intent,driver.epoch == epoch else { return false }
        let result = await driver.task.value
        guard result.reservation == intent,result.epoch == epoch else { return false }
        observeRetirement(result) // idempotent with the independent receipt observer
        return restartReady(intent:intent,epoch:epoch)
    }
    private func restartReady(intent: UUID,epoch: UUID) -> Bool {
        guard reservation == intent,ownerEpoch == epoch,let retirement else { return false }
        return retirement.success && retirement.reservation == intent && retirement.epoch == epoch && lifecycleDriver == nil && permission == nil && protection == nil && output == nil && !quarantine
    }
    func restartReady() -> Bool {
        guard let reservation else { return false }
        return restartReady(intent:reservation,epoch:ownerEpoch)
    }
    func beginShutdown(_ reply: @escaping (Bool) -> Void) {
        reserveShutdown()
        guard let intent = reservation else { reply(false); return }
        let epoch = ownerEpoch
        Task { [weak self] in
            guard let self,self.reservation == intent,self.ownerEpoch == epoch else { reply(false); return }
            let result = await self.drainRestart()
            reply(result && self.restartReady(intent:intent,epoch:epoch))
        } // reply-only continuation outside resource driver, bound to its original intent
    }
    /// Test/application joins only registered actual tasks; callers bound their own wait.
    func drainActions() async {
        for _ in 0..<16 {
            let pending = work.values.map(\.task)
            if pending.isEmpty { return }
            for task in pending { await task.value }
            await Task.yield() // allow reply-only identity clearing; no resource work is detached here
        }
    }
    func releaseRestart() { reservation = nil; publish() } // no capture/ASR/output revival or bootstrap
    func cancelShutdown() { releaseRestart() }
    // MARK: Notes (lane 02)
    private func createNote(continuing: UUID?) -> UUID? {
        guard let d = dependencies,let created = try? d.wall() else { model.message = "Recording couldn't start."; return nil }
        let sources: [NoteRecord.Source]
        switch sourceChoice {
        case .microphone: sources = [.init(label:"Microphone",kind:"microphone")]
        case .selectedApplication(let app):
            sources = (d.applicationCapability == .production ? [.init(label:"Microphone",kind:"microphone")] : []) + [.init(label:app.label,kind:"application")]
        }
        // S2: every new note keeps its audio; the ledger flag is set once the store is idle after Stop.
        let record = NoteRecord(id:UUID(),created:created,sources:sources,status:.recording,route:"onDevice",audioKept:true,continues:continuing)
        do { try d.library.create(record) } catch { model.message = "Recording couldn't start. Parla couldn't create the note."; return nil }
        activeNote = record.id; onNoteChanged?(record.id)
        return record.id
    }
    private func noteStarted(_ note: UUID) { lostSource = nil; publish(); pendingEvents.append(.started(note,sources:model.source)) }
    /// A start that ended without capture is no longer active. If its store admitted nothing, no note is left behind;
    /// otherwise the note stays `recording` for startup recovery.
    private func abandonUnstarted(_ note: UUID) {
        guard activeCapture == nil else { return }
        if activeNote == note { activeNote = nil }
        guard !(ownerNote == note && (owner?.metadata != nil || owner?.state != .idle)) else { return }
        if ownerNote == note { ownerNote = nil } // the idle owner holds no session; the next switch drops it
        if (try? dependencies?.library.remove(note)) != nil { onNoteChanged?(note) }
    }
    /// Cancels processing so a recording can start; the caller awaits the returned task (its actual settle).
    private func yieldProcessing() -> Task<Void,Never>? {
        guard let task = work[.transcription]?.task else { return nil }
        cancelTranscription(); return task
    }
    private func switchOwner(to note: UUID,explicitReentry: Bool = false) async throws -> MeetingSessionOwner {
        if ownerNote != note { try await release() }
        return try ensureOwner(note:note,explicitReentry:explicitReentry)
    }
    /// Detaches the loaded store so another note's store can open. Its work has already settled.
    private func release() async throws {
        if let old = deadline { old.task.cancel(); await old.task.value; if deadline?.id == old.id { deadline = nil } }
        guard let value = owner else { ownerNote = nil; return }
        if value.state != .detached {
            guard await value.beginShutdown() else { value.cancelQuit(); throw MeetingSession.Failure.held }
            try await value.committedDetach()
        }
        owner = nil; ownerNote = nil; verifiedText = nil
    }
    private func noteStopped(_ value: MeetingSessionOwner,userStopped: Bool) async {
        guard let note = ownerNote,activeNote == note else { return }
        if failedStart == note,owner === value,value.state == .unavailable,value.metadata == nil,
           !value.snapshot.pendingStart,!value.snapshot.phaseActive {
            failedStart = nil; discardRefusedAdmission(note); return
        }
        guard value.state == .stopped,value.metadata != nil else { return }
        let failed = failedStart == note; failedStart = nil
        // Store admission is not audio admission: a start that failed and captured nothing leaves no note.
        if failed,value.metadata?.chunks.isEmpty == true {
            do { try await value.delete(id:UUID()); captureRetired(value); try removeLoadedNote() }
            catch { activeNote = nil } // the note stays `recording`; startup recovery reopens it
            return
        }
        activeNote = nil; silentChunks.formUnion(value.silentChunks)
        if value.metadata?.kept == false { try? await value.setKeep(true) } // S2
        guard let saved = value.metadata else { return }
        reconcile(note,saved)
        pendingEvents.append(.stopped(note,reason:lowSpace ? .headroom : saved.terminal ?? .normalStop)); lowSpace = false
        // Only explicit evidence (the native source-ended signal via applicationSourceInvalidated) is source loss;
        // coverage uncertainty is not, and a user Stop never is.
        if let label = lostSource,!userStopped,!failed { pendingEvents.append(.sourceLost(note,label:label)) }
        lostSource = nil
    }
    /// The store refused admission (space or any other error), so nothing was captured. `finishStopSaving` left the
    /// owner `.unavailable` only because it holds no session (with a session it runs `stop()`, which ends `.stopped`
    /// or throws). Its lease was retired cold: no descriptors or holds remain, but the kept concern means it can
    /// never detach. Drop it and remove the empty note folder through the library.
    private func discardRefusedAdmission(_ note: UUID) {
        activeCapture = nil; owner = nil; ownerEpoch = UUID(); verifiedText = nil
        do { try removeLoadedNote() } catch { activeNote = nil; ownerNote = nil } // the folder stays `recording`; startup recovery reopens it
    }
    /// The same metadata reconciliation after Stop and after recovery. A store that refused Keep (a quit)
    /// stays `recording` so startup recovery finishes it.
    private func reconcile(_ note: UUID,_ saved: MeetingSessionStore.Metadata) {
        let duration = NoteTimeline.place(saved.chunks).end
        updateNote(note) {
            if saved.kept { $0.status = .saved }
            $0.durationMs = duration
            $0.sources = saved.selections.map { .init(label:$0.label,kind:$0.kind == .microphone ? "microphone" : "application") }
        }
    }
    private func syncKeep(_ metadata: MeetingSessionStore.Metadata?) {
        guard let metadata,let note = ownerNote else { return }
        let expires = metadata.kept ? nil : metadata.rawExpires
        guard synced?.note != note || synced?.kept != metadata.kept || synced?.expires != expires else { return }
        synced = (note,metadata.kept,expires)
        updateNote(note) { $0.audioKept = metadata.kept; $0.audioExpires = expires }
    }
    /// note.json writes are best effort: a failed write never stops capture or processing.
    @discardableResult private func updateNote(_ note: UUID,_ change: (inout NoteRecord) -> Void) -> Bool {
        guard (try? dependencies?.library.update(note,change)) != nil else { return false }
        onNoteChanged?(note); return true
    }
    private func removeLoadedNote() throws {
        guard let note = ownerNote,let d = dependencies else { return }
        if activeNote == note { activeNote = nil }
        try d.library.remove(note); ownerNote = nil; onNoteChanged?(note)
    }
    /// Change 5: the pre-notes slot becomes one note, once. A slot that cannot be read is adopted too,
    /// so its recovery delete stays reachable.
    private func adoptLegacyRecording(_ d: Dependencies) async throws {
        guard !legacyChecked,let legacy = d.legacyRoot,owner == nil else { return }
        guard try !d.library.list().notes.contains(where:\.legacyRecording) else { legacyChecked = true; return }
        let note = UUID(), value = makeOwner(root:legacy,note:note)
        do { try await value.openMetadata() } catch {}
        legacyChecked = true
        guard value.metadata != nil || value.state == .unavailable else { owner = nil; ownerNote = nil; return }
        let metadata = value.metadata
        let created = try metadata?.created ?? d.wall()
        try d.library.create(NoteRecord(id:note,created:created,
            sources:(metadata?.selections ?? []).map { .init(label:$0.label,kind:$0.kind == .microphone ? "microphone" : "application") },
            status:.saved,route:"onDevice",audioKept:metadata?.kept ?? false,audioExpires:metadata.flatMap { $0.kept ? nil : $0.rawExpires },legacyRecording:true))
        onNoteChanged?(note)
    }
    /// Recovery and audio housekeeping, one note's store at a time. A broken note never blocks the rest.
    private func maintainNotes(_ d: Dependencies) async {
        guard let now = try? d.wall(),let notes = try? d.library.list().notes else { return }
        for note in notes {
            if note.status == .transcribing { updateNote(note.id) { $0.status = .saved }; continue }
            let recover = note.status == .recording, expire = !note.audioKept && (note.audioExpires ?? .max) <= now
            guard recover || expire else { continue }
            do {
                let value = try await switchOwner(to:note.id)
                try await value.openMetadata() // bootstrap recovery seals what the interrupted run left
                if recover,value.metadata == nil,value.state == .idle { try removeLoadedNote(); continue }
                if recover,value.state == .expired {
                    // ponytail: the store's own 30-day deadline passed before Keep was applied, and the store refuses
                    // Keep from then on. Its expiry retires the store so this owner never blocks other notes or a new
                    // recording. Keeping such audio needs Keep set at admission (a ParlaCore change).
                    try await value.evaluateExpiry(deleteID:UUID())
                    updateNote(note.id) { $0.status = .failed; $0.failure = "This recording expired before Parla could reopen it."; $0.audioKept = false; $0.audioExpires = nil }
                    continue
                }
                // Keep comes before any expiry, so a recovered note's audio survives its raw deadline (S2).
                if recover,value.metadata?.kept == false { try await value.setKeep(true) }
                try await value.evaluateExpiry(deleteID:UUID())
                if recover,let saved = value.metadata { reconcile(note.id,saved) }
            } catch { continue }
        }
    }
    private func storageFailure() { model.message = "Couldn't open the saved meeting."; if owner?.protectionQuarantined == true { quarantine = true } }
    private func publish(_ snapshot: MeetingSessionOwner.Snapshot? = nil) {
        let snapshot = snapshot ?? owner?.snapshot
        model.captureOwned = activeCapture != nil
        model.recoveryDeleteAvailable = owner?.canDeleteUnavailableMeetingData == true
        model.state = snapshot?.state ?? .idle; model.metadata = snapshot?.metadata; model.busy = !work.isEmpty || permission != nil || reservation != nil || lifecycleDriver != nil
        if let active = activeCapture {
            model.source = active.microphone == nil ? active.selection.label : "Microphone + " + active.selection.label
        } else { model.source = snapshot?.metadata?.selections.map(\.label).joined(separator:" + ") ?? frozenInput?.label ?? "Saved microphone" }
        if let verifiedText,verifiedText.metadata == snapshot?.metadata { model.text = verifiedText.text } else { model.text = nil }
    }
}
extension MeetingHubController {
    enum NoteEvent: Equatable {
        case started(UUID,sources: String)
        case stopped(UUID,reason: MeetingSession.Reason)
        case sourceLost(UUID,label: String)   // the app's audio ended; the note was stopped and saved
        case sourceRefused(label: String)     // app audio could not start
    }
    /// nil when refused; the reason is in `model.message`.
    func startNote(source: SourceChoice,continuing: UUID?) -> UUID? {
        var note: UUID?
        if acceptSourceChoice(source) {
            switch sourceChoice {
            case .microphone: note = startMicrophoneConsented(continuing:continuing)
            case .selectedApplication:
                if let challenge = prepareApplicationStart() { note = confirmApplicationStart(challengeID:challenge.id,affirmed:true,continuing:continuing) }
            }
        }
        if note == nil,model.message == nil { model.message = "Recording can't start right now. Try again in a moment." }
        return note
    }
    func stopNote() { stopAndSave() }
    /// Notes waiting for a transcript or notes, oldest first. Derived from note.json; there is no queue file.
    var queuedNotes: [UUID] {
        let notes = (try? dependencies?.library.list().notes) ?? []
        return notes.filter { [.saved,.transcribing,.writing].contains($0.status) }.reversed().map(\.id)
    }
    func deleteNote(_ id: UUID) async throws {
        guard !busy,admits,idle,let d = dependencies else { throw MeetingSession.Failure.held }
        try await perform(.delete) { [weak self] in
            guard let self else { return }
            self.verifiedText = nil; self.owner?.revokeTextReads()
            let value = try await self.switchOwner(to:id,explicitReentry:true)
            do { try await value.openMetadata() } catch { guard value.canDeleteUnavailableMeetingData else { throw error } }
            if value.canDeleteUnavailableMeetingData { try await value.deleteAllUnavailableMeetingData() }
            else if value.metadata != nil { self.cancelDeadline(); try await value.delete(id:UUID()); self.captureRetired(value) }
            await self.settleOldDeadline(session:nil)
            try d.library.remove(id); if self.ownerNote == id { self.ownerNote = nil }; self.onNoteChanged?(id)
        }
    }
    func setKeepAudio(_ id: UUID,_ keep: Bool) async throws {
        guard !busy,admits,idle else { throw MeetingSession.Failure.held }
        try await perform(.keep) { [weak self] in
            guard let self else { return }
            let value = try await self.switchOwner(to:id,explicitReentry:true)
            try await value.openMetadata(); try await value.setKeep(keep)
            await self.settleOldDeadline(session:nil)
            try await value.evaluateExpiry(deleteID:UUID()); self.armExpiry()
        }
    }
    /// The Retry table (lane 07): `.saved` re-runs transcription then notes, `.writing` writes notes again from the
    /// existing transcript, nil offers no Retry. Only a Retry over edited notes replaces `notes.previous.json`, with those notes. A ready note's closed gap goes
    /// back to transcription when `chunks` (that note's own store) holds a sealed chunk for it that can be transcribed
    /// again; a capture loss or removed audio falls through to the next row. `chunks` nil means not checked yet: the
    /// gap is offered, and `retryNote` opens the note's store and checks before anything runs. `edited` (the current or the
    /// kept notes) refuses `.saved`: a new transcript renumbers the lines those notes cite.
    static func retryStep(_ record: NoteRecord,transcript: NoteTranscript?,document: NoteDocument?,
                          chunks: [MeetingSessionStore.ChunkMetadata]?,edited: Bool = false) -> NoteRecord.Status? {
        switch record.status {
        case .failed: return record.failedStep == "notes" ? .writing : record.failedStep == "transcript" && !edited ? .saved : nil
        case .ready where !edited && transcript?.gaps.contains(where:{ retranscribable($0,chunks) }) == true: return .saved
        case .ready where document?.incompleteWindows.isEmpty == false: return .writing
        default: return nil
        }
    }
    /// A closed gap that `transcribeNote` built from a chunk it can transcribe again (same track and placed start); with
    /// `chunks` nil (not checked yet), any closed gap. Never a measured gap: that audio was not captured.
    static func retranscribable(_ gap: NoteTranscript.Gap,_ chunks: [MeetingSessionStore.ChunkMetadata]?) -> Bool {
        guard gap.end != nil,gap.measured != true else { return false }
        guard let chunks else { return true }
        let starts = NoteTimeline.place(chunks).starts
        return chunks.contains { $0.track == gap.track && starts[$0.id] == gap.start
            && $0.stage == .sealed && !$0.audioRemoved && $0.accepted == nil }
    }
    /// The chunk facts of the note whose store is open; nil for any other note.
    func storeChunks(_ id: UUID) -> [MeetingSessionStore.ChunkMetadata]? { ownerNote == id ? owner?.metadata?.chunks : nil }
    /// Re-queues by the Retry table; the queue runs it as soon as the controller is idle. A ready note with a closed gap
    /// first opens its own store to check its chunks, so that check waits while busy (throws `.held`).
    func retryNote(_ id: UUID) async throws {
        guard let d = dependencies,!regenerating.contains(id),let first = try? d.library.load(id) else { return }
        func edited() throws -> Bool { let edits = try d.library.editedNotes(id); return edits.current || edits.previous }
        var chunks = storeChunks(id)
        if try !edited(),first.status == .ready,chunks == nil,(try? readTranscript(id,d))??.gaps.contains(where:{ Self.retranscribable($0,nil) }) == true {
            chunks = try await openChunks(id)
        }
        guard !regenerating.contains(id),let record = try? d.library.load(id),
              let step = Self.retryStep(record,transcript:try? readTranscript(id,d),document:try? readNotes(id,d),chunks:chunks ?? [],
                                        edited:try edited()) else { return }
        updateNote(id) { $0.status = step; $0.failure = nil; $0.failedStep = nil }
        processQueue()
    }
    /// Opens the note's own store and returns its chunk facts after expiry is applied (none once it expired).
    private func openChunks(_ id: UUID) async throws -> [MeetingSessionStore.ChunkMetadata] {
        guard !busy,admits,idle else { throw MeetingSession.Failure.held }
        var chunks: [MeetingSessionStore.ChunkMetadata] = []
        try await perform(.metadata) { [weak self] in
            guard let self else { return }
            let value = try await self.switchOwner(to:id,explicitReentry:true)
            try await value.openMetadata(); try await value.evaluateExpiry(deleteID:UUID()); self.armExpiry()
            chunks = value.metadata.map { $0.expired ? [] : $0.chunks } ?? []
        }
        return chunks
    }
    private func readTranscript(_ id: UUID,_ d: Dependencies) throws -> NoteTranscript? {
        try d.library.readTranscript(id).map { try JSONDecoder().decode(NoteTranscript.self,from:$0) }
    }
    private func readNotes(_ id: UUID,_ d: Dependencies) throws -> NoteDocument? {
        try d.library.readNotes(id).map { try JSONDecoder().decode(NoteDocument.self,from:$0) }
    }
    // MARK: Transcript (lane 04)
    private static let untranscribed = "This recording couldn't be transcribed."
    /// When nothing records or runs, the oldest note waiting for its transcript is transcribed. Every run ends
    /// `ready`, `failed` or, only when cancelled (a recording started, settings changed, quit), `saved` again.
    private func processQueue() {
        guard automaticProcessing,admits,idle,!busy,let d = dependencies,
              let next = (try? d.library.list().notes)?.last(where:{ [.saved,.transcribing,.writing].contains($0.status) }) else { return }
        // Lane 07: a note left `.writing` (cancelled, quit, or Retry) needs only its transcript and the model.
        let note = next.id, writing = next.status == .writing
        guard updateNote(note,{ $0.status = writing ? .writing : .transcribing }) else { return } // a note that can't be marked is not retried in a loop
        let authority = MeetingRecognitionExecution.Authority(); batch = authority; activeNote = note
        launch(.transcription) { [weak self] in
            guard let self else { return }
            do {
                if writing {
                    guard let transcript = try self.readTranscript(note,d) else { throw MeetingSession.Failure.unavailable }
                    try await self.writeNotes(note,transcript,authority:authority,d)
                } else { try await self.transcribeNote(note,authority:authority,d) }
            }
            catch where authority.current && self.admits {
                self.updateNote(note) { $0.status = .failed; $0.failedStep = "transcript"; $0.failure = Self.untranscribed }
            } catch {}
            self.updateNote(note) { if $0.status == .transcribing { $0.status = .saved } }
            if self.activeNote == note { self.activeNote = nil }
            if self.batch === authority { self.batch = nil; self.frozenConfiguration = nil }
            await self.settleOldDeadline(session:nil)
        }
    }
    /// Transcribes each sealed chunk without text (silence is skipped, any other failure is a gap), then builds
    /// transcript.json from every accepted result. Cues live only in memory; a chunk accepted in an earlier run
    /// becomes one line spanning the chunk.
    private func transcribeNote(_ note: UUID,authority: MeetingRecognitionExecution.Authority,_ d: Dependencies) async throws {
        let value = try await switchOwner(to:note,explicitReentry:true)
        try await value.openMetadata(); try await value.evaluateExpiry(deleteID:UUID())
        guard authority.current else { throw CancellationError() }
        guard let metadata = value.metadata,value.state == .stopped,!metadata.expired,!metadata.deleting,!metadata.unavailable else { throw MeetingSession.Failure.unavailable }
        // Known silence is skipped first: no attempt, no model, and no need for a ready engine.
        let silent = silentChunks.union(value.silentChunks)
        let remaining = metadata.chunks.filter { $0.stage == .sealed && !$0.audioRemoved && $0.accepted == nil && !silent.contains($0.id) }
        var cues: [UUID:[NoteTranscript.Cue]] = [:], failed: Set<UUID> = []
        let step: (@MainActor (MeetingSessionStore.ChunkMetadata) async throws -> RecognitionSegments?)?
        do { step = remaining.isEmpty ? nil : try chunkStep(value,session:metadata.session,epoch:ownerEpoch,authority:authority,d) }
        catch { step = nil; failed = Set(remaining.map(\.id)) } // engine not ready or settings unreadable: gaps, then Retry
        if let step {
            for chunk in remaining {
                do { cues[chunk.id] = try await step(chunk)?.cues.map { .init(start:$0.start,end:$0.end,text:$0.text) } }
                catch is FileRecognitionBatch.NoSpeech {} // silent: nothing to show and nothing missing
                catch { guard authority.current,admits else { throw error }; failed.insert(chunk.id) }
            }
        }
        let texts = Dictionary(try await value.acceptedTexts(authorized:authority.currentClosure).map { ($0.chunk,$0.text) },uniquingKeysWith:{ a,_ in a })
        guard let saved = value.metadata else { throw MeetingSession.Failure.unavailable }
        let placed = NoteTimeline.place(saved.chunks)
        let chunks = saved.chunks.map { c in
            NoteTranscript.Chunk(audio:c.id.uuidString,track:c.track,start:placed.starts[c.id] ?? 0,duration:Int64(clamping:c.frames/16),
                text:texts[c.id],cues:cues[c.id],lost:failed.contains(c.id) || c.stage == .interrupted || c.stage == .unavailable)
        }
        // Lane 07: the store's unknown coverage stays with the note as a gap with no end, so the page shows it for any
        // note without opening its store.
        let transcript = NoteTranscript.build(chunks:chunks,speakers:saved.selections.count > 1 ? ["You","Others"] : [],
                                              measuredGaps:placed.gaps + (saved.unknownCoverage ? [.init(track:0,start:placed.end,end:nil)] : []),
                                              approximate:placed.approximate)
        try d.library.writeTranscript(note,JSONEncoder().encode(transcript))
        let unheard = !failed.isEmpty && texts.isEmpty // every chunk that had speech failed
        guard !unheard else {
            updateNote(note) { $0.status = .failed; $0.failedStep = "transcript"; $0.failure = Self.untranscribed; Self.dateTitle(&$0) }
            return
        }
        try await writeNotes(note,transcript,authority:authority,d)
    }
    // MARK: Notes (lane 07)
    private static let notesFailed = "Notes couldn't be written."
    /// A note with no title after processing is titled from its date.
    private static func dateTitle(_ record: inout NoteRecord) {
        if record.title.isEmpty,!record.titleEdited { record.title = NoteExport.dateTitle(record.created) }
    }
    /// After the transcript: notes unless the route is off or nothing was heard. A model failure keeps the transcript
    /// and marks the note failed at "notes"; a cancel leaves it `.writing` for the queue.
    private func writeNotes(_ note: UUID,_ transcript: NoteTranscript,authority: MeetingRecognitionExecution.Authority,_ d: Dependencies) async throws {
        let settings = try d.settings()
        guard settings.notesRoute != "off",!transcript.lines.isEmpty else {
            updateNote(note) { $0.route = settings.notesRoute; $0.status = .ready; $0.failedStep = nil; $0.failure = nil; Self.dateTitle(&$0) }
            return
        }
        guard let record = try? d.library.load(note) else { return }
        var kind = record.kindChosen, template: NoteKind?
        do { template = try Self.template(kind,settings) } catch { kind = nil } // its template is gone: Auto
        guard updateNote(note,{ $0.status = .writing; $0.route = settings.notesRoute; $0.kindChosen = kind }) else { return }
        guard authority.current else { throw CancellationError() }
        do {
            let task = try generate(transcript,fixedKind:kind,template:template,settings); notesTask = task
            defer { if notesTask == task { notesTask = nil } }
            let document = try await task.value
            guard authority.current else { throw CancellationError() }
            try d.library.writeNotes(note,JSONEncoder().encode(document),keepPrevious:d.library.editedNotes(note).current)
            updateNote(note) { Self.adopt(document,into:&$0) }
        } catch where authority.current && !(error is CancellationError) {
            updateNote(note) { $0.status = .failed; $0.failedStep = "notes"; $0.failure = Self.notesFailed; Self.dateTitle(&$0) }
        }
    }
    private static func adopt(_ document: NoteDocument,into record: inout NoteRecord) {
        record.kind = document.kind; record.status = .ready; record.failedStep = nil; record.failure = nil
        if !record.titleEdited { record.title = document.title }
        dateTitle(&record)
    }
    /// The person's template a note was given; nil for Auto and the built-in kinds. Throws when it is gone or unusable.
    private static func template(_ kind: String?,_ settings: Settings) throws -> NoteKind? {
        guard let kind,NoteKind.named(kind) == nil else { return nil }
        guard let found = settings.noteTemplates.first(where:{ $0.id == kind }) else { throw MeetingSession.Failure.unavailable }
        return try found.validatedTemplate()
    }
    /// `template` is the one `fixedKind` names, if any: only that template is ever sent, and the note is stored under its
    /// headings, not the short section ids the model answers with.
    private func generate(_ transcript: NoteTranscript,fixedKind: String?,template: NoteKind?,_ settings: Settings) throws -> Task<NoteDocument,Error> {
        let resolved = try (noteModel ?? productionNoteModel)(settings), now = (try? dependencies?.wall()) ?? 0
        let sent = template?.prompted()
        return Task {
            let written = try await NoteGenerator.generate(transcript:transcript,kinds:NoteKind.all + (sent.map { [$0] } ?? []),fixedKind:fixedKind,
                                                           windowBytes:resolved.windowBytes,route:settings.notesRoute,modelName:resolved.name,now:now,
                                                           model:resolved.model)
            guard let sent,written.kind == sent.id else { return written }
            let sections = written.sections.map { section in
                NoteDocument.Section(id:sent.sections.first { $0.id == section.id }?.heading ?? section.id,items:section.items)
            }
            return NoteDocument(kind:written.kind,title:written.title,sections:sections,route:written.route,model:written.model,
                                generatedAt:written.generatedAt,dropped:written.dropped,incompleteWindows:written.incompleteWindows)
        }
    }
    private func productionNoteModel(_ settings: Settings) throws -> (model: NoteModel,name: String,windowBytes: Int) {
        if settings.notesRoute == "provider",let d = dependencies {
            let provider = try NoteModels.provider(settings:settings,credentials:d.settingsObject.credentials)
            return (provider.model,provider.name,NoteGenerator.providerWindowBytes)
        }
        guard let model = NoteModels.onDevice() else { throw NoteGenerator.Failure.noNotes }
        return (model,"Apple Intelligence",NoteGenerator.onDeviceWindowBytes)
    }
    /// Lane 06 "Switching kind": nil is Auto. Needs no store, so it runs while another note records. The choice (nil
    /// clears it) and the route are saved first, so a failure keeps the choice for Retry and the page never claims the
    /// transcript stayed on this Mac after a provider saw it. On success the old notes become `notes.previous.json`,
    /// unless an edited copy is kept there and they are not edited; on failure the notes files are untouched and the
    /// error is thrown.
    func regenerateNote(_ id: UUID,kind: String?) async throws {
        guard let d = dependencies,!regenerating.contains(id) else { throw MeetingSession.Failure.held }
        let record = try d.library.load(id), settings = try d.settings()
        guard record.status == .ready || (record.status == .failed && record.failedStep == "notes"),
              settings.notesRoute != "off",let transcript = try readTranscript(id,d),!transcript.lines.isEmpty else { throw MeetingSession.Failure.held }
        let template = try Self.template(kind,settings) // before anything is saved or sent
        regenerating.insert(id); defer { regenerating.remove(id) }
        try d.library.update(id) { $0.kindChosen = kind; $0.route = settings.notesRoute }; onNoteChanged?(id)
        let document = try await generate(transcript,fixedKind:kind,template:template,settings).value
        let edits = try d.library.editedNotes(id)
        try d.library.writeNotes(id,JSONEncoder().encode(document),keepPrevious:edits.current || !edits.previous)
        updateNote(id) { Self.adopt(document,into:&$0) }
    }
    /// Saves an edited document over `opened`, the bytes its editor read; throws, leaving the notes as they are, when the
    /// file has changed or the note is being transcribed or written. `lines` pairs each line's old id with its new one.
    func saveNotes(_ id: UUID,_ document: NoteDocument,opened: Data,lines: [(old: String,new: String)]) throws -> Data {
        guard let d = dependencies,!regenerating.contains(id) else { throw MeetingSession.Failure.held }
        let record = try d.library.load(id), data = try JSONEncoder().encode(document)
        guard record.status == .ready || record.status == .failed else { throw MeetingSession.Failure.held }
        // Ticks go first, so a saved task never loses its tick; a save that is then refused takes them back,
        // or a later line with the same words would appear done.
        let ticks = lines.filter { record.checked.contains($0.old) && !record.checked.contains($0.new) }.map(\.new)
        if !ticks.isEmpty { try d.library.update(id) { $0.checked += ticks } }
        do { guard try d.library.replaceNotes(id,opened:opened,with:data) else { throw MeetingSession.Failure.held } }
        catch { if !ticks.isEmpty { try? d.library.update(id) { $0.checked.removeAll(where:ticks.contains) } }; throw error }
        onNoteChanged?(id); return data
    }
    /// Puts `notes.previous.json` back, once (lane 06: offered until used); false when there is none. Edited notes are
    /// swapped with it instead, so they stay restorable.
    @discardableResult func restorePreviousNotes(_ id: UUID) throws -> Bool {
        guard let d = dependencies,!regenerating.contains(id) else { throw MeetingSession.Failure.held }
        guard try d.library.editedNotes(id).current ? d.library.restorePreviousNotes(id) : d.library.takePreviousNotes(id) else { return false }
        if let document = try readNotes(id,d) { updateNote(id) { $0.kindChosen = document.kind; Self.adopt(document,into:&$0) } }
        return true
    }
    func renameNote(_ id: UUID,title: String) {
        let trimmed = title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateNote(id) { $0.title = String(trimmed.prefix(200)); $0.titleEdited = true }
    }
    /// Ticks are stored by item id, so a tick survives a reload, and a kind switch only where the item is unchanged.
    func setTask(_ id: UUID,item: String,checked: Bool) {
        updateNote(id) { $0.checked.removeAll { $0 == item }; if checked { $0.checked.append(item) } }
    }
    /// One sealed chunk's audio, for playing a proof. Needs the note's store, so it waits while busy; the read is
    /// page-bound (leaving the page revokes it).
    func readNoteAudio(_ id: UUID,chunk: UUID) async throws -> Data {
        guard page,!busy,admits,idle else { throw MeetingSession.Failure.held }
        let authority = MeetingRecognitionExecution.Authority(); playback?.revoke(); playback = authority
        var data: Data?
        try await perform(.text) { [weak self] in
            guard let self else { return }
            let value = try await self.switchOwner(to:id,explicitReentry:true)
            try await value.openMetadata()
            data = try await value.readSource(chunk:chunk,authorized:authority.currentClosure)
        }
        guard authority.current,let data else { throw CancellationError() }
        return data
    }
    /// The note whose store is open, if any; its live store facts (`model.metadata`) belong to it.
    var loadedNote: UUID? { ownerNote }
    var library: NoteLibrary? { dependencies?.library }
    private func perform(_ kind: Kind,_ body: @escaping () async throws -> Void) async throws {
        guard work[kind] == nil else { throw MeetingSession.Failure.held }
        let outcome = Task { @MainActor in try await body() }
        launch(kind) { _ = await outcome.result }
        // Return only once the work is gone, so the caller can act again at once.
        if let entry = work[kind] { await entry.task.value; finished(kind,entry.id) }
        try await outcome.value
    }
}
extension MeetingRecognitionExecution.Authority {
    var currentClosure: @Sendable () -> Bool { { [self] in current } }
}
