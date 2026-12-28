import AppKit
import AVFoundation
import Combine
import ParlaCore
import ServiceManagement
import UniformTypeIdentifiers

/// A dictionary, snippet or replacement editor row.
protocol VocabularyRow: Identifiable, Equatable where ID == UUID {
    associatedtype Saved: Equatable
    var saved: Saved? { get set }
}

/// UI state for the Hub window, bridging the existing stores. Main-thread only
/// (same contract as HUD) — mutations come from SwiftUI or AppDelegate on main.
final class HubModel: ObservableObject {
    // `saved`: the entry this row was loaded from or last saved as; nil for a new row.
    struct WordRow: VocabularyRow {
        let id = UUID()
        var text = ""
        var saved: String?
    }
    struct SnippetRow: VocabularyRow {
        let id = UUID()
        var trigger = ""
        var expansion = ""
        var saved: LiteralReplacement?
    }

    struct ReplacementRow: VocabularyRow {
        let id = UUID()
        var source = ""
        var replacement = ""
        var saved: LiteralReplacement?
    }

    let microphoneTest: MicrophoneTestController
    let store: SettingsStore
    let history: HistoryStore
    var audioImportPageActive = false
    let templates: GuidedTemplateOwner
    var templatesPageActive = false
    @Published var templateDocument = GuidedTemplateDocument()
    @Published var selectedTemplateID: UUID?
    @Published var templateEditor: GuidedTemplateDefinition?
    /// View-facing: set when leaving Meetings would end a recording, so the Hub can ask first.
    @Published var meetingExitRequest: MeetingExitRequest?
    var templateEditorBase: UUID?
    @Published var templateMessage: String?
    private var templateObserver: AnyCancellable?
    let audioImport: AudioImportOwner
    var savedAudioImport: SavedAudioImportOwner? { audioImport.savedImports }
    var vocabularyExportPanel: () -> URL? = {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "parla-vocabulary.json"
        return panel.runModal() == .OK ? panel.url : nil
    }
    var vocabularyExportWriter: (Data, URL) throws -> Void = { try $0.write(to:$1,options:.atomic) }
    var audioImportPicker: () -> URL? = HubModel.selectAudioImportURL
    var audioImportPreparationEpoch: () -> UUID? = { nil }
    var audioImportExportPanel: (String) -> URL? = HubModel.selectAudioImportExportURL
    var onAudioImport: (AudioImportOwner.Job, @escaping (Result<AudioImportOwner.Completed, Error>) -> Void) -> Void = { job, done in
        job.source.cancel(); job.operation.finish()
        done(.failure(RecordingStore.Failure("Transcription isn't available.")))
    }
    // Wired by AppDelegate to its existing actions.
    var modelSelectionEpoch = UUID()
    @Published var parakeetSnapshot = ParakeetSnapshot() { didSet {
        if oldValue != parakeetSnapshot { templates.preparationChanged() }
        if audioImport.job?.configuration.request.selection.engine == .parakeet || savedAudioImport?.currentEngine == .parakeet,
           (parakeetSnapshot.refusal != nil && parakeetSnapshot.refusal != .configuration && oldValue.refusal != parakeetSnapshot.refusal
            || oldValue.phase == .ready && (parakeetSnapshot.phase == .installed || parakeetSnapshot.phase == .blocked) && parakeetSnapshot.refusal != .configuration) {
            audioImport.invalidate("Speech settings changed. Choose the file again.")
        }
    } }
    private var parakeetObserver: AnyCancellable?
    private weak var parakeetOwner: ParakeetPreparation?
    var parakeetChoiceRefusal: ParakeetInstallationRefusal? {
        MainActor.assumeIsolated { parakeetOwner?.choiceRefusal ?? (parakeetOwner == nil ? .releaseIntegrity : nil) }
    }
    /// Only "not offered here" hides the Parakeet section; busy/transient refusals keep its progress and Cancel visible.
    var parakeetUnavailable: Bool {
        // Builds without the Parakeet product (every normal release) never offer it.
        ParakeetProductBuildInput.expected == nil || [.releaseIntegrity, .terms, .trustedProduct, .unsupportedHost].contains(parakeetChoiceRefusal)
    }
    var parakeetProfileChoiceRefusal: ParakeetInstallationRefusal? {
        guard loadError == nil, saveError == nil else { return .configuration }
        return MainActor.assumeIsolated { parakeetOwner?.profileChoiceRefusal ?? (parakeetOwner == nil ? .releaseIntegrity : nil) }
    }
    func parakeetControlSnapshot(_ id: ParakeetPreparation.TargetID) -> ParakeetSnapshot {
        MainActor.assumeIsolated { parakeetOwner?.controlSnapshot(for: id) ?? parakeetSnapshot }
    }
    func parakeetTarget(_ id: ParakeetPreparation.TargetID) -> ParakeetPreparation.SavedTarget? {
        guard loadError == nil, saveError == nil else { return nil }
        return MainActor.assumeIsolated { parakeetOwner?.savedTarget(id) }
    }
    func parakeetAction(_ action: ParakeetPreparation.Action, target: ParakeetPreparation.SavedTarget) {
        guard loadError == nil, saveError == nil else { return }
        templates.cancel("Form canceled."); audioImport.invalidate("Speech settings changed. Choose the file again.")
        MainActor.assumeIsolated { meetingHub?.revokePreparation(.parakeet); parakeetOwner?.act(action, target: target) }
    }
    /// Only a successful disk save/reload (or explicit fresh load) grants targets.
    private func reloadParakeetConfiguration() {
        guard let parakeetOwner else { return }
        let saved = store.load()
        MainActor.assumeIsolated { parakeetOwner.configure(saved, valid: store.lastError == nil && saveError == nil) }
    }
    var onParakeetAction: (ParakeetPreparation.Action, UUID) -> Void = { _, _ in }
    var onParakeetCancel: (UUID) -> Void = { _ in }
    var onParakeetDraftChanged: () -> Void = {}
    @MainActor func bindParakeet(_ owner: ParakeetPreparation) {
        parakeetOwner = owner
        reloadParakeetConfiguration()
        parakeetSnapshot = owner.snapshot
        parakeetObserver = owner.$snapshot.sink { [weak self] in self?.parakeetSnapshot = $0 }
        onParakeetAction = { [weak self, weak owner] action, token in
            guard let self, self.loadError == nil, self.saveError == nil else { return }
            guard let target = owner?.savedTarget(.global), target.admissionToken == token else { return }
            self.templates.cancel("Form canceled."); self.audioImport.invalidate("Speech settings changed. Choose the file again.")
            self.meetingHub?.revokePreparation(.parakeet)
            owner?.act(action, target: target)
        }
        onParakeetCancel = { [weak self, weak owner] token in self?.meetingHub?.revokePreparation(.parakeet); self?.audioImport.invalidate("Preparation canceled."); owner?.cancel(token: token) }
        onParakeetDraftChanged = { [weak self,weak owner] in MainActor.assumeIsolated { self?.meetingHub?.revokePreparation(.parakeet); owner?.draftChanged() } }
    }
    @Published var appleSpeechSnapshot = AppleSpeechSnapshot() { didSet {
        if oldValue != appleSpeechSnapshot { templates.preparationChanged() }
        if audioImport.job?.configuration.request.selection.engine == .appleSpeech || savedAudioImport?.currentEngine == .appleSpeech,
           appleSpeechSnapshot.refusal != nil, appleSpeechSnapshot.refusal != .configuration,
           oldValue.refusal != appleSpeechSnapshot.refusal {
            audioImport.invalidate("Speech settings changed. Choose the file again.")
        }
    } }
    private var appleSpeechObserver: AnyCancellable?
    var onAppleSpeechAction: (AppleSpeechPreparation.Action, String, UUID) -> Void = { _, _, _ in }
    var onAppleSpeechCancel: (UUID) -> Void = { _ in }
    var onAppleSpeechDraftChanged: () -> Void = {}
    @MainActor func bindAppleSpeech(_ owner: AppleSpeechPreparation) {
        appleSpeechSnapshot = owner.snapshot
        appleSpeechObserver = owner.$snapshot.sink { [weak self] in self?.appleSpeechSnapshot = $0 }
        onAppleSpeechAction = { [weak self, weak owner] action, locale, token in
            guard let self, let owner else { return }
            guard self.loadError == nil, self.saveError == nil else { return }
            self.templates.cancel("Form canceled."); self.audioImport.invalidate("Speech settings changed. Choose the file again.")
            if action != .recheck { self.meetingHub?.revokePreparation(.appleSpeech) }
            owner.deliberateEntry()
            owner.act(action, locale: locale, token: token)
        }
        onAppleSpeechCancel = { [weak self, weak owner] token in self?.meetingHub?.revokePreparation(.appleSpeech); self?.audioImport.invalidate("Preparation canceled."); owner?.cancel(token: token) }
        onAppleSpeechDraftChanged = { [weak self,weak owner] in MainActor.assumeIsolated { self?.meetingHub?.revokePreparation(.appleSpeech); owner?.draftChanged() } }
    }
    @Published var observedRecognition: (selection: RecognitionSelection, capabilities: RecognitionCapabilities)?
    var recognitionCapabilities: RecognitionCapabilities {
        if settings.recognitionEngine == .appleSpeech { return .appleSpeech }
        if settings.recognitionEngine == .parakeet { return .parakeet }
        guard let observedRecognition,
              observedRecognition.selection == RecognitionRequest(settings: settings).selection else {
            return RecognitionCapabilities()
        }
        return observedRecognition.capabilities
    }
    func dictationLanguageDetail(for value: Settings) -> String? {
        switch value.recognitionEngine {
        case .appleSpeech:
            return value.language == nil ? "Apple Speech can’t auto-detect. It will use English (United States)."
                : "macOS may download the language during setup."
        case .parakeet: return "Parakeet filters by writing system. Auto-detect allows all 25 supported languages."
        case .cloud: return "Language support depends on your server."
        case .whisper, .invalid: return nil
        }
    }

    func dictationLanguageWarning(for value: Settings) -> String? {
        let request = RecognitionRequest(settings: value)
        if let refusal = request.languageRefusal { return refusal.description }
        let cloud = value.recognitionEngine == .cloud
        let local = cloud ? request.whisperFallback : request
        let prefix = cloud ? "Local fallback is unavailable. " : ""
        if let refusal = local.languageRefusal { return prefix + refusal.description }
        if local.language != "en", local.selection.engine == .whisper,
           observedRecognition?.selection == local.selection, observedRecognition?.capabilities.modelLanguages == .englishOnly,
           let refusal = local.loadedModelRefusal(.englishOnly) {
            return prefix + refusal.description
        }
        return nil
    }

    var recognitionCapabilityDetail: String {
        let request = RecognitionRequest(settings: settings)
        if let reason = request.languageRefusal { return reason.description }
        let engine = request.selection.engine
        if engine == .appleSpeech || engine == .parakeet { return "Dictionary words are used for cleanup only." }
        if engine == .invalid { return AppleSpeechRefusal.configuration.message }
        return recognitionCapabilities.modelLanguages == .englishOnly ? "This model understands English only." : ""
    }
    @Published var catalogDownloads: [String: CatalogDownloadRow] = [:]
    var onCatalogDownloadAction: (CatalogDownloadAction, ModelCatalog.Model) -> Void = { _, _ in }
    var catalogDownloadObserver: AnyCancellable?
    var onDownloadModel: (ModelCatalog.Model) -> Void = { _ in }
    var onOpenSettingsFile: () -> Void = {}
    var onSaved: () -> Void = {}
    var onRecognitionPreviewRevoked: () -> Void = {}
    /// Passive catalog projection only. Saved missing IDs remain represented.
    var recognitionPreviewChoices: [ModelCatalog.Model] {
        ModelCatalog.all.filter { ModelCatalog.isInstalled($0) }
    }
    var recognitionPreviewUnavailableID: String? {
        guard let id = settings.recognitionPreviewModelID,
              !recognitionPreviewChoices.contains(where: { $0.id == id }) else { return nil }
        return id
    }
    @Published var preparationSnapshot = PreparationSnapshot(.off) { didSet { if oldValue != preparationSnapshot { templates.preparationChanged() } } }
    var onPreparationDraftDisabled: () -> Void = {}
    var onPreparationConsent: (UUID) throws -> Void = { _ in throw PreparationRefusal.trackingUnavailable }
    var onPreparationBeforeSave: (Settings) throws -> Void = { _ in }
    var onPreparationSaved: (Settings) -> Void = { _ in }
    var onPreparationSaveFailed: () -> Void = {}
    var onPreparationSaveDeferred: () -> Void = {}
    var onPreparationSelection: (UUID, RecognitionRequest) -> Void = { _, _ in }
    var onPreparationAction: (NativePreparation.Action, UUID) -> Void = { _, _ in }
    private var requestedPreparationConsent: UUID?
    private var preparedConsent: UUID?
    func setPreparationEnabled(_ value: Bool) {
        if value { requestedPreparationConsent = UUID(); settings.nativePreparationConsent = requestedPreparationConsent }
        else { requestedPreparationConsent = nil; settings.nativePreparationConsent = nil; onPreparationDraftDisabled() }
        settings.nativePreparationSafeStartEnabled = value
    }
    func savePreparationDraft() { save() }
    /// Early controls use settings only; no credential migration, native status, mic, history or model setup.
    func refreshPreparationConfiguration() {
        flushPendingSave()
        loading = true
        defer { loading = false }
        settings = store.load(); settingsBase = settings; loadError = store.lastError
        failoverBackups = settings.cleanupFailover?.backups ?? []; failoverReview = nil
        if !settings.energyActivityShadowEnabled { onActivityShadowRevoked() }
        loadVocabularyRows(from: settings)
        reloadParakeetConfiguration()
        if loadError == nil { onPreparationSaved(settings) } else { onPreparationSaveFailed() }
    }
    private var originalCopyController: OriginalCopyController?
    private var originalCopyObserver: AnyCancellable?
    @Published private(set) var originalCopyStatus: OriginalCopyStatus = .disabled

    func bindOriginalCopy(_ controller: OriginalCopyController) {
        originalCopyController = controller
        originalCopyObserver = controller.$status.sink { [weak self] in self?.originalCopyStatus = $0 }
        controller.refresh()
    }
    func refreshOriginalCopy() { originalCopyController?.refresh() }
    func clearLastOriginal() { originalCopyController?.clear() }
    func copyLastOriginal() {
        guard let token = originalCopyStatus.token else { return }
        originalCopyController?.copyOriginal(token: token)
    }
    var onScratchpadDictionaryDraftChanged: () -> Void = {}
    private var scratchpadPreferenceObserver: AnyCancellable?
    var onMouseBindingSaved: () -> Void = {}
    var onRetryInput: () -> Void = {}
    @Published var inputTapStatus = InputTapStatus.unavailable
    var onActivityShadowRevoked: () -> Void = {}
    var onCanceledCaptureConfigurationChanged: (Bool) -> Void = { _ in }
    var onCanceledCaptureInvalidate: () -> Void = {}
    var onClearAutomationResult: () -> Void = {}
    var onHistoryCleared: () -> Void = {}
    var onAutomationEnabledChanged: (Bool) -> Void = { _ in }
    /// Onboarding's sandboxed tryout, wired straight to the recorder and whisper
    /// by AppDelegate — never through the dictation machine, so the transcript
    /// can only ever come back here. Start returns why it refused, nil = live.
    var onShortcutBegin: () -> CaptureAdmission.Lease? = { nil }
    var onShortcutEnd: (CaptureAdmission.Lease) -> Void = { _ in }
    var onTryoutCancel: () -> Void = {}
    var onTryoutStart: () -> String? = { "Not available" }
    var onTryoutStop: (TryoutCompletion) -> Void = { $0("") }
    /// Shortcuts › Practise Shortcut reopens onboarding's try-out step.
    @Published var practiceRequested = false
    /// Set by the try-out step while it is shown; AppDelegate also needs the
    /// Hub window to be key before push-to-talk goes to the try-out.
    var practiceArmed = false
    var onPracticeEnd: () -> Void = {}
    let practiceEdges = PassthroughSubject<ShortcutPractice.Action, Never>()

    // The editable draft's base survives unrelated store.load() calls.
    var settingsBase = Settings()
    private var activityShadowDraftTouched = false
    @Published var settings = Settings() { didSet {
        if !loading, oldValue.cloudTranscription.baseURL != settings.cloudTranscription.baseURL
            || oldValue.recognitionEngine != settings.recognitionEngine && settings.recognitionEngine == .cloud {
            cloudKeyDraft = ""; refreshCloudKeyStatus()
        }
        // Cloud is batch-only: live preview needs a local model, not "Same as dictation".
        if !loading, settings.recognitionEngine == .cloud, settings.streamPreviewEnabled, settings.recognitionPreviewModelID == nil {
            let installed = recognitionPreviewChoices.filter { model in
                var preview = settings
                preview.recognitionEngine = .whisper
                preview.whisperModelPath = ModelCatalog.path(for: model)
                return RecognitionRequest(settings: preview).languageRefusal == nil
            }
            let own = RecognitionFactory.ownedModel(path: RecognitionRequest(settings: settings).modelPath)
            settings.recognitionPreviewModelID = (installed.first { $0.id == own?.id } ?? installed.first)?.id
        }
        if !loading {
            store.observeCleanupFailoverDraft(from: oldValue, to: settings); failoverReview = nil; failoverMessage = nil
            store.observeSurroundingTextDraft(from: oldValue, to: settings); surroundingReview = nil; surroundingMessage = nil
        }
        if GuidedTemplateOwner.Configuration(oldValue) != GuidedTemplateOwner.Configuration(settings)
            || oldValue.guidedTemplates != settings.guidedTemplates { templates.relevantDraftChanged() }
        if !loading, oldValue != settings { savedAudioImport?.invalidate("Settings changed, so the transcript was closed.") }
        if AudioImportOwner.Configuration(oldValue) != AudioImportOwner.Configuration(settings) { audioImport.settingsChanged() }

        if !loading, oldValue.energyActivityShadowEnabled != settings.energyActivityShadowEnabled { activityShadowDraftTouched = true }
        if !loading, oldValue != settings { onRecognitionPreviewRevoked(); onActivityShadowRevoked() }
        let speechChanged = oldValue.recognitionEngine != settings.recognitionEngine
            || oldValue.language != settings.language || oldValue.appleSpeechLocale != settings.appleSpeechLocale
            || oldValue.parakeetModelID != settings.parakeetModelID || oldValue.parakeetLanguageFilter != settings.parakeetLanguageFilter
        if !loading, speechChanged || oldValue.profiles != settings.profiles { onAppleSpeechDraftChanged() }
        if !loading, speechChanged || oldValue.whisperModelPath != settings.whisperModelPath
            || oldValue.cloudTranscription != settings.cloudTranscription {
            modelSelectionEpoch = UUID()
            onPreparationSelection(modelSelectionEpoch, RecognitionRequest(settings: settings))
        }
        if !loading, oldValue.nativePreparationSafeStartEnabled, !settings.nativePreparationSafeStartEnabled { onPreparationDraftDisabled() }
        if !loading, !settings.canceledCaptureUndoEnabled { onCanceledCaptureInvalidate() }
        if !loading, oldValue.keepLastOriginalEnabled != settings.keepLastOriginalEnabled,
           !settings.keepLastOriginalEnabled { clearLastOriginal() }
        if !loading, settings.automationEnabled != oldValue.automationEnabled { onAutomationEnabledChanged(settings.automationEnabled) }
        if oldValue.cleanup.provider != settings.cleanup.provider || oldValue.cleanup.baseURL != settings.cleanup.baseURL {
            credentialDraft = ""
            credentialMessage = store.migrationError
            if !loading {
                refreshCredentialStatus()
                if settings.usesAppleIntelligence { recheckLocalCleanup() }
            }
        }
        if LocalCleanupConfiguration(settings: oldValue) != LocalCleanupConfiguration(settings: settings) {
            localCleanupStatus = .unknown
        }
        if !loading, oldValue.dictionary != settings.dictionary || oldValue.snippets != settings.snippets || oldValue.replacements != settings.replacements {
            onScratchpadDictionaryDraftChanged()
        }
        var oldWithoutShadow = oldValue; oldWithoutShadow.energyActivityShadowEnabled = false
        var newWithoutShadow = settings; newWithoutShadow.energyActivityShadowEnabled = false
        let onlyShadow = oldValue.energyActivityShadowEnabled != settings.energyActivityShadowEnabled && oldWithoutShadow == newWithoutShadow
        touch(invalidateParakeet: !onlyShadow)
    } }
    @Published var failoverBackups: [CleanupBackup] = [] { didSet {
        if !loading, oldValue != failoverBackups {
            store.revokeCleanupFailover(); failoverReview = nil; failoverMessage = nil
        }
    } }
    @Published private(set) var surroundingReview: SurroundingTextReview?
    @Published private(set) var surroundingPolicy: SurroundingTextPolicy?
    @Published var surroundingMessage: String?
    var surroundingState: String {
        guard let policy = surroundingPolicy, policy.revision != nil else { return "Off for online cleanup" }
        return store.surroundingTextIsPaused ? "Paused — turn it on again to resume" : "On for " + policy.target
    }
    func surroundingDraftChanged() {
        store.revokeSurroundingTextContext(); surroundingReview = nil; surroundingMessage = nil
    }
    func surroundingProfileDraftChanged(from old: DictationProfile, to new: DictationProfile) {
        if old != new { surroundingDraftChanged() }
    }
    private func surroundingActionReady() -> Bool {
        guard !hasPendingSettingsSave, loadError == nil, saveError == nil,
              settings.outputMode == .cleanup, settings.cleanupEnabled, !settings.usesAppleIntelligence,
              settings.cleanupFailover == nil else {
            surroundingReview = nil
            surroundingMessage = "Nearby text needs cleanup turned on with an online provider, output set to Cleaned up, no backup cleanup, and your changes saved."
            return false
        }
        return true
    }
    func reviewSurrounding(profileID: UUID) {
        guard surroundingActionReady() else { return }
        do { surroundingReview = try store.reviewSurroundingText(profileID: profileID); surroundingMessage = nil }
        catch { surroundingReview = nil; surroundingMessage = "Save this profile and your cleanup settings first." }
    }
    func confirmSurrounding() {
        guard surroundingActionReady(), let review = surroundingReview else { return }
        do {
            surroundingPolicy = try store.confirmSurroundingText(review)
            surroundingReview = nil
            surroundingMessage = "Nearby text is on for this app."
        } catch { surroundingReview = nil; surroundingMessage = "Settings changed. Try again." }
    }
    func disableSurrounding(profileID: UUID) {
        // Intent revokes even if strict review or exact byte CAS subsequently fails.
        surroundingDraftChanged()
        do {
            try store.disableSurroundingText()
            surroundingPolicy = nil; surroundingMessage = "Nearby text is off."
        } catch { surroundingMessage = "Paused, but couldn't save. Fix settings.json and turn it off again." }
    }
    func surroundingDisclosure(_ policy: SurroundingTextPolicy) -> String {
        "With each dictation in \(policy.target), Parla will send about 256 characters of text before the cursor — text you didn’t dictate — "
        + "to \(policy.primary.provider) (\(policy.primary.endpoint), model \(policy.primary.model)). Text after the cursor is never sent, and Parla doesn’t save nearby text. "
        + Self.surroundingKeyNote(policy.primary)
        + "Changing this profile, your cleanup settings or your dictionary pauses this until you turn it on again."
    }
    private static func surroundingKeyNote(_ primary: CleanupChainIdentity) -> String {
        guard primary.source != "on-device" else { return "" }
        let env = primary.source.components(separatedBy: "environment:").dropFirst().first?.components(separatedBy: ">").first
        let key = env.map { "Uses the API key in \($0) if it’s set, otherwise the key saved in Parla. " } ?? "Uses the API key saved in Parla. "
        return key + "Each request may be billed by \(primary.provider), even if Parla rejects the reply because a different model answered. "
    }

    @Published private(set) var failoverReview: CleanupFailoverReview?
    @Published var failoverMessage: String?
    @Published private var failoverKeyDrafts: [CredentialScope: String] = [:]
    private func failoverKeyScope(_ index: Int) -> CredentialScope? {
        guard failoverBackups.indices.contains(index) else { return nil }
        let row = failoverBackups[index]
        return row.provider == "anthropic" ? .anthropic : try? CredentialScope.compatible(row.baseURL)
    }
    func failoverKeyDraft(_ index: Int) -> String { failoverKeyScope(index).flatMap { failoverKeyDrafts[$0] } ?? "" }
    func setFailoverKeyDraft(_ index: Int, _ value: String) {
        guard let scope = failoverKeyScope(index) else { return }
        failoverKeyDrafts[scope] = value
    }
    private var failoverPrerequisiteMessage: String? {
        guard settings.outputMode == .cleanup, settings.cleanupEnabled else {
            return "Backups need cleanup turned on and Dictation output set to Cleaned up (AI Cleanup)."
        }
        return nil
    }
    var failoverState: String {
        guard let policy = settings.cleanupFailover, policy.review != nil else { return "Off" }
        if let message = failoverPrerequisiteMessage { return "Paused — " + message }
        guard policy.isReviewed(for: settings), !store.cleanupFailoverIsPaused else { return "Paused — review backups to turn them back on" }
        return "On (except for profiles with their own cleanup model)"
    }
    private func failoverEligibilityReady() -> Bool {
        guard let message = failoverPrerequisiteMessage else { return true }
        failoverReview = nil; failoverMessage = message
        return false
    }
    private func failoverActionReady() -> Bool {
        guard !hasPendingSettingsSave, loadError == nil, saveError == nil else {
            failoverReview = nil
            failoverMessage = "Wait for settings to save, then try again."
            return false
        }
        return true
    }
    func reviewFailover() {
        guard failoverActionReady(), failoverEligibilityReady() else { return }
        do {
            failoverReview = try store.reviewCleanupFailover(backups: failoverBackups)
            failoverMessage = nil
        } catch { failoverReview = nil; failoverMessage = "Couldn't check backups. Review each one's server, model and key." }
    }
    func confirmFailover() {
        guard failoverActionReady(), failoverEligibilityReady(), let review = failoverReview else { return }
        do {
            let policy = try store.confirmCleanupFailover(review)
            adoptFailover(policy); failoverMessage = "Backups are on."
        } catch { failoverReview = nil; failoverMessage = "Settings changed. Review backups again." }
    }
    func saveFailoverDraft() {
        guard failoverActionReady() else { return }
        do {
            let policy = try store.editCleanupFailover(backups: failoverBackups, expected: settings.cleanupFailover)
            adoptFailover(policy); failoverMessage = "Backups saved. Review them to turn them on."
        } catch { failoverMessage = "Couldn't save backups. Check each server and try again." }
    }
    func disableFailover() {
        // Revocation is immediate even on a disk fault; ordinary debounce stays owed.
        do {
            let policy = try store.disableCleanupFailover(expected: settings.cleanupFailover)
            adoptFailover(policy); failoverMessage = "Backups are off."
        } catch { failoverReview = nil; failoverMessage = "Backups are paused, but couldn't save. Fix settings.json and turn them off again." }
    }
    func loadFailoverDraft() {
        guard failoverActionReady() else { return }
        do { adoptFailover(try store.savedRetrySnapshot().cleanupFailover) }
        catch { failoverMessage = "Couldn't load saved backups. Fix settings.json." }
    }
    private func adoptFailover(_ policy: CleanupFailoverPolicy?) {
        let wasLoading = loading; loading = true
        settings.cleanupFailover = policy; settingsBase.cleanupFailover = policy
        failoverBackups = policy?.backups ?? []; failoverReview = nil
        loading = wasLoading
    }
    func moveFailoverBackup(_ index: Int, by offset: Int) {
        guard failoverBackups.indices.contains(index), failoverBackups.indices.contains(index + offset) else { return }
        failoverBackups.swapAt(index, index + offset)
    }
    func changeFailoverKey(_ index: Int, remove: Bool = false) {
        guard loadError == nil, saveError == nil, failoverBackups.indices.contains(index),
              remove || !failoverKeyDraft(index).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return } // blank: nothing saved, nothing sent
        do {
            let row = failoverBackups[index]; try row.validate()
            guard row.source == .scopedKeychain else { throw CleanupFailoverFailure.configuration }
            let scope = row.provider == "anthropic" ? CredentialScope.anthropic : try CredentialScope.compatible(row.baseURL)
            // ponytail: not changeCredential, which would flush the owed settings save; same Keychain slots, so Witty still hears of it.
            let key = remove ? nil : failoverKeyDraft(index)
            let removed = remove ? removedKeyFingerprint(scope) : nil
            try store.changeCredential(scope: scope, replacement: key)
            if key != nil { providerKeySaved(scope) }
            if let removed, let provider = linkProvider(scope) { onProviderKeyRemoved(provider, removed) }
            failoverKeyDrafts.removeValue(forKey: scope); failoverMessage = "Key updated."
        } catch { failoverMessage = "Couldn't update the key. Check the server and try again." }
    }
    @Published var localCleanupStatus: LocalCleanupReason? = .unknown
    var localCleanupRuntime = LocalCleanupRuntime()
    func recheckLocalCleanup() {
        localCleanupStatus = localCleanupRuntime.recheck(LocalCleanupConfiguration(settings: settings))
    }
    enum SetupCleanup { case offer, configured, unavailable, customOutput }
    @Published private var setupProviderConfigured = false

    var setupCleanup: SetupCleanup {
        guard settings.outputMode == .cleanup, settings.cleanupEnabled else { return .customOutput }
        if settings.usesAppleIntelligence || setupProviderConfigured { return .configured }
        return localCleanupStatus == nil ? .offer : .unavailable
    }

    var setupCleanupError: String? { saveError == nil ? nil : "Couldn't save that. Try again." }

    @discardableResult
    func finishCleanupStep(useAppleIntelligence: Bool) -> Bool {
        guard useAppleIntelligence, setupCleanup == .offer else { return true }
        recheckLocalCleanup()
        refreshSetupProvider()
        guard setupCleanup == .offer else { return false }
        let previous = settings.cleanup.provider
        settings.cleanup.provider = "apple-intelligence"
        flushPendingSave()
        guard saveError == nil, loadError == nil else {
            // Don't leave a failed opt-in in the draft for a later, unrelated save.
            loading = true
            settings.cleanup.provider = previous
            loading = false
            refreshCredentialStatus()
            return false
        }
        return true
    }

    private func refreshSetupProvider() {
        // Anthropic is the fresh-install default. A locked key still counts as configured.
        setupProviderConfigured = !["", "anthropic"].contains(settings.cleanup.provider)
            || cleanupIsConfigured(settings: settings, env: credentialEnvironment(), credentials: store.credentials)
    }

    /// Practice never sends the transcript to a service or records usage.
    func tryoutCleanup() -> Pipeline? {
        guard settings.usesAppleIntelligence, settings.outputMode == .cleanup, settings.cleanupEnabled,
              loadError == nil, saveError == nil else { return nil }
        return Pipeline(outputSettings: settings, bundleID: nil, failureLogging: .contentFree) { [localCleanupRuntime] saved in
            try makeCleanupClient(settings: saved, env: [:], credentials: CredentialStore.shared,
                                  localRuntime: localCleanupRuntime, usage: { _, _, _ in })
        }
    }

    @Published var credentialDraft = ""
    @Published var credentialStatus = ""
    @Published var credentialIssue: String?
    @Published var credentialMessage: String?
    var credentialEnvironment: () -> [String: String] = { ProcessInfo.processInfo.environment }

    func refreshCredentialStatus() {
        if !settings.onboardingCompleted { refreshSetupProvider() }
        credentialStatus = cleanupCredentialSource(settings: settings, env: credentialEnvironment(), credentials: store.credentials, readsKey: true)
        credentialIssue = cleanupConfigurationIssue(settings: settings, env: credentialEnvironment(), credentials: store.credentials)
    }

    func retryCredentialMigration() {
        flushPendingSave()
        credentialMessage = store.migrateCredentials()
        if credentialMessage == nil {
            loading = true
            settings.anthropicApiKey = nil; settings.cleanup.apiKey = nil
            settingsBase.anthropicApiKey = nil; settingsBase.cleanup.apiKey = nil
            loading = false
            if saveError != nil { touch() }
        }
        refreshCredentialStatus()
    }

    /// Keep typing out of settings until editing ends, including when the retained window closes.
    @Published var cloudBaseURLDraft: String?
    func commitCloudBaseURL() {
        guard let draft = cloudBaseURLDraft else { return }
        cloudBaseURLDraft = nil
        if draft != settings.cloudTranscription.baseURL { settings.cloudTranscription.baseURL = draft }
    }

    /// Cloud transcription's key: Keychain only, scoped to the canonical base URL.
    @Published var cloudKeyDraft = ""
    @Published private(set) var cloudKeyStatus: CredentialStatus?
    @Published var cloudKeyMessage: String?
    static func cloudHost(_ baseURL: String) -> String? { CloudTranscriptionSettings.host(baseURL) }
    func refreshCloudKeyStatus() {
        cloudKeyStatus = (try? CredentialScope.compatible(settings.cloudTranscription.baseURL)).map { store.credentials.status($0) }
    }
    func changeCloudKey(remove: Bool) {
        guard loadError == nil else { cloudKeyMessage = "Fix settings.json before changing keys."; return }
        // Changing scope clears the key field. Keep the draft submitted by this Save.
        let submitted = cloudKeyDraft
        commitCloudBaseURL()
        if !remove { cloudKeyDraft = submitted }
        guard remove || !cloudKeyDraft.isEmpty else { return }
        flushPendingSave()
        guard saveError == nil else { cloudKeyMessage = "Fix the settings error before changing keys."; return }
        do {
            let scope = try CredentialScope.compatible(settings.cloudTranscription.baseURL)
            try store.changeCredential(scope: scope, replacement: remove ? nil : cloudKeyDraft)
            cloudKeyDraft = ""; cloudKeyMessage = nil
        } catch { cloudKeyMessage = (error as? CredentialFailure)?.description ?? "Couldn't update the key. Try again." }
        refreshCloudKeyStatus(); refreshCredentialStatus() // the cleanup key may share this entry
    }

    func saveCredential() { changeCredential(remove: false) }
    func removeCredential() { changeCredential(remove: true) }
    private func changeCredential(remove: Bool) {
        guard loadError == nil else { credentialMessage = "Fix settings.json before changing keys."; return }
        guard remove || !credentialDraft.isEmpty else { return }
        do {
            credentialMessage = try changeCredential(scope: CredentialScope.selected(settings), replacement: remove ? nil : credentialDraft)
            credentialDraft = ""
        } catch { credentialMessage = (error as? CredentialFailure)?.description ?? "Couldn't update the key. Try again." }
        refreshCredentialStatus(); refreshCloudKeyStatus()
    }

    /// The one way the Hub saves (or, with nil, removes) a provider key: AI Cleanup, the Keys page and
    /// key sync (while the Hub exists) land here. SettingsStore.saveCredential drops a plaintext copy
    /// on disk; this also drops it from the Hub's drafts and tells Witty about the new key. Throws
    /// CredentialFailure; returns a migration note when other keys still need to move to Keychain.
    @discardableResult func changeCredential(scope: CredentialScope, replacement: String?) throws -> String? {
        guard loadError == nil else { throw CredentialFailure("Fix settings.json before changing keys.") }
        let replacement = replacement?.trimmingCharacters(in: .whitespacesAndNewlines) // the store trims too
        if replacement?.isEmpty == true { return nil }
        flushPendingSave()
        guard saveError == nil || store.migrationError != nil else { throw CredentialFailure("Fix the settings error before changing keys.") }
        defer { refreshCredentialStatus() }
        let removed = replacement == nil ? removedKeyFingerprint(scope) : nil
        let note = try store.saveCredential(scope: scope, replacement: replacement)
        // Same rule as the store's on-disk strip. Never rehydrate a secret or replace unsaved endpoint/model drafts.
        if scope == .anthropic { settings.anthropicApiKey = nil }
        else if (try? CredentialScope.compatible(settings.cleanup.baseURL)) == scope { settings.cleanup.apiKey = nil }
        if replacement != nil { providerKeySaved(scope) }
        if let removed, let provider = linkProvider(scope) { onProviderKeyRemoved(provider, removed) }
        return note
    }

    /// A saved key in a slot Witty shares goes to Witty. Tests replace it.
    var onProviderKeySaved: (LinkProvider) -> Void = { p in
        onMainActor { WittyKeySync.shared.localSaved(p) } // skips keys Witty just sent
    }
    /// A removed key in a slot Witty shares: Witty removes its copy when it is the same key (`fp`, read before removal).
    /// Tests replace both.
    var onProviderKeyRemoved: (LinkProvider, String) -> Void = { p, fp in
        onMainActor { WittyKeySync.shared.localRemoved(p, fp: fp) } // skips a removal Witty just sent
    }
    /// Whether removals reach Witty (sharing is on); the Keychain is read for a fingerprint only then. Tests replace it.
    var sharesKeysWithWitty: () -> Bool = { Thread.isMainThread && MainActor.assumeIsolated { WittyKeySync.shared.sharing } }
    private func removedKeyFingerprint(_ scope: CredentialScope) -> String? {
        guard linkProvider(scope) != nil, sharesKeysWithWitty(),
              case let .value(key) = store.credentials.read(scope, interactive: false) else { return nil }
        return LinkKeyFingerprint.of(key)
    }
    private func linkProvider(_ scope: CredentialScope) -> LinkProvider? { LinkProvider.allCases.first { $0.scope == scope } }
    private func providerKeySaved(_ scope: CredentialScope) {
        if let provider = linkProvider(scope) { onProviderKeySaved(provider) }
    }

    @Published var words: [WordRow] = [] { didSet { if !loading { surroundingDraftChanged(); templates.relevantDraftChanged(); onScratchpadDictionaryDraftChanged(); audioImport.invalidate("Dictionary changed. Choose the file again.") }; touch() } }
    @Published var dictionaryProposals: [DictionaryLearner.Proposal] = []
    var onDictionaryProposalResolved: (DictionaryLearner.Proposal) -> Void = { _ in }
    @Published var snippets: [SnippetRow] = [] { didSet { if !loading { surroundingDraftChanged(); onScratchpadDictionaryDraftChanged(); audioImport.invalidate("Dictionary changed. Choose the file again.") }; touch() } }
    @Published var replacements: [ReplacementRow] = [] { didSet { if !loading { surroundingDraftChanged(); onScratchpadDictionaryDraftChanged(); audioImport.invalidate("Dictionary changed. Choose the file again.") }; touch() } }
    @Published var importPreview: VocabularyImportPreview?
    @Published var transferMessage: String?
    /// settings.json decode error. Editing is disabled while non-nil so the hub
    /// never clobbers a file the user needs to hand-fix (same rule as the menu).
    @Published var loadError: String? { didSet { if loadError != nil { surroundingDraftChanged(); store.revokeCleanupFailover(); failoverReview = nil; templates.cancel("Settings unavailable."); audioImport.invalidate("Settings can't be read."); onActivityShadowRevoked(); onScratchpadDictionaryDraftChanged(); onParakeetDraftChanged() } } }
    @Published var saveError: String? { didSet { if saveError != nil { surroundingDraftChanged(); store.revokeCleanupFailover(); failoverReview = nil; templates.cancel("Settings save failed."); audioImport.invalidate("Settings could not be saved."); onActivityShadowRevoked(); onScratchpadDictionaryDraftChanged(); onParakeetDraftChanged() } } }
    @Published var modelLoaded = false
    /// The resident model's prompt budget and its unique instance id, read
    /// transiently; nil when none is loaded.
    var vocabularyBudget: () -> (budget: PromptBudget, model: UUID)? = { nil }
    private var vocabularyMemo: (words: [String], model: UUID?, count: Int)?
    /// Words that reach the speech prompt. The view re-renders per keystroke, so
    /// recompute only when the words or the loaded model change (models share a
    /// capacity but not a tokenizer).
    func retainedVocabularyCount() -> (count: Int, exact: Bool) {
        let list = words.map(\.text), resident = vocabularyBudget()
        if let memo = vocabularyMemo, memo.words == list, memo.model == resident?.model {
            return (memo.count, resident != nil)
        }
        let count = VocabularyHints.select(list, budget: resident?.budget).count
        vocabularyMemo = (list, resident?.model, count)
        return (count, resident != nil)
    }
    @Published var downloadProgress: Double? // non-nil while downloading
    @Published var downloadingModel: ModelCatalog.Model?
    /// Why the last download failed, nil once another one starts.
    @Published var downloadError: String?
    @Published var historyEntries: [HistoryEntry] = []
    @Published var pendingHistory: [HistoryEntry] = []
    @Published var historyError: String?
    @Published var historyExport: HistoryExportRequest?
    @Published var historyExportMessage: String?
    let diagnostics: DiagnosticStore
    @Published var diagnosticReview: Data?
    @Published var diagnosticMessage: String?
    var diagnosticPanel: (DiagnosticSaveRequest) -> URL? = DiagnosticSaveRequest.select
    var diagnosticWriter: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    let recordings: RecordingStore
    let recoveryPlayback = RecoveryPlayback()
    @Published var recoveryRows: [RecordingStore.Descriptor] = []
    @Published var recordingSummary = RecordingStore.Summary(count: 0, bytes: 0)
    @Published var recoveryMessage: String?
    @Published var recoveryPolicyStatus: String?
    @Published var recoveryStoreError: String?
    @Published var recoveryPreview: RecoveryPreview?
    @Published var playingRecordingID: String?
    var recoveryClock: () -> Date = Date.init
    var onRecoveryTranscribe: (RecordingStore.Lease, RecognitionRequest, @escaping (Result<String, Error>) -> Void) -> Void = { _, _, done in
        done(.failure(RecordingStore.Failure("Transcription isn't available.")))
    }
    private var recordingObserver: AnyCancellable?
    let recordingDirectory: URL
    var historyExportPanel: (HistoryExportSaveRequest) -> URL? = HistoryExportSaveRequest.select
    var historyExportWriter: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    var historyExportClock: () -> Date = Date.init
    var historyRetryTasks: [UUID: Task<Result<(String, HistoryRetryProvenance), Error>, Never>] = [:]
    var recoveryOperation: PendingOperation?
    var recoveryLease: RecordingStore.Lease?
    @Published var historyRetries: [UUID: HistoryRetryPreview] = [:]
    @Published var historyRetryMessage: String?
    var retryEnvironment: () -> [String: String] = { ProcessInfo.processInfo.environment }
    var localRetryScheduler: LocalHistoryRetryScheduler?
    var retryFactory: HistoryRetryRequest.Factory
    var retryClock: () -> Date = Date.init
    let experimentalRetryOwner: ExperimentalHistoryRetryOwner
    var segmentedRetryFactory: HistoryRetryRequest.SegmentedFactory
    var segmentedRetryNow: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var segmentedRetrySleep: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }

    @Published var requestedPage: HubPage? { didSet { if let requestedPage, requestedPage != .templates { templates.cancel("Form canceled."); cancelTemplateEditor() } } }
    private var historyObserver: AnyCancellable?
    private let clipboard: ((String) -> Void)?
    @Published var launchAtLogin = false
    @Published var micGranted = false
    @Published var axGranted = false
    @Published var screenGranted = false
    @Published var wittyCard = WittyCard.notInstalled
    /// Why the last recorded shortcut was refused, nil when nothing was.
    @Published var lastRecognitionProfile: String?
    @Published var lastOutputProfile: String?
    @Published var presetError: String?
    @Published var profileError: String?
    @Published var hotkeyError: String? {
        didSet { if hotkeyError == nil { hotkeyRefusal = nil } }
    }
    private var hotkeyRefusal: (bindings: HotkeyBindings, attempted: KeyChord?)?
    let shortcutLabels: ShortcutLabels
    @Published private(set) var shortcutRevision = 0
    private var shortcutObserver: AnyCancellable?

    func shortcutDisplay(_ chord: KeyChord) -> String { shortcutLabels.formatter.display(chord) }
    func shortcutDisplay(_ chord: KeyChord?) -> String { chord.map(shortcutDisplay) ?? "Unbound" }
    var commandShortcutDisplay: String { "⇧ " + shortcutDisplay(settings.hotkeys.pushToTalk) }

    private func refreshHotkeyError() {
        guard let refusal = hotkeyRefusal, let problem = refusal.bindings.problem(display: shortcutDisplay) else { return }
        hotkeyError = refusal.attempted.map { "\(shortcutDisplay($0)) won't work — \(problem)." } ?? problem
    }

    var loading = false
    private var saveItem: DispatchWorkItem?
    var hasPendingSettingsSave: Bool { saveItem != nil }

    var meetingPageActive = false
    let meetingHub: MeetingHubController?
    init(store: SettingsStore, history: HistoryStore, clipboard: ((String) -> Void)? = nil,
         recordings: RecordingStore = .shared, shortcutLabels: ShortcutLabels = ShortcutLabels(),
         retryHTTP: @autoclosure @escaping () -> HTTPPosting = URLSessionPoster(), diagnostics: DiagnosticStore = .shared,
         microphoneTest: MicrophoneTestController = MicrophoneTestController(),
         experimentalRetryOwner: ExperimentalHistoryRetryOwner = ExperimentalHistoryRetryOwner(),
         audioImport: AudioImportOwner = AudioImportOwner(), templates: GuidedTemplateOwner = GuidedTemplateOwner(), meetingHub: MeetingHubController? = nil) {
        self.meetingHub = meetingHub
        self.templates = templates
        self.audioImport = audioImport
        self.experimentalRetryOwner = experimentalRetryOwner
        self.microphoneTest = microphoneTest
        self.diagnostics = diagnostics
        self.shortcutLabels = shortcutLabels
        self.store = store
        self.retryFactory = { settings, environment, access, usage in
            try makeCleanupClient(settings: settings, env: environment, credentials: store.credentials, access: access, http: retryHTTP(), usage: usage)
        }
        self.segmentedRetryFactory = { settings, environment, access, policy, usage in
            try makeCleanupClient(settings: settings, env: environment, credentials: store.credentials,
                                  access: access, http: HistoryRetryHTTP(policy: policy), executionPolicy: policy, usage: usage)
        }
        self.history = history
        self.clipboard = clipboard
        self.recordings = recordings
        self.recordingDirectory = recordings.directory
        audioImport.bind(store)
        shortcutObserver = shortcutLabels.$revision.sink { [weak self] revision in
            self?.shortcutRevision = revision
            self?.refreshHotkeyError()
        }
        // Repeated disk errors are deduplicated by the store to bound refresh notifications.
        recordingObserver = NotificationCenter.default.publisher(for: RecordingStore.didChange, object: recordings)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshRecoveryProjection() }
        historyObserver = NotificationCenter.default.publisher(for: HistoryStore.didChange, object: history)
            .sink { [weak self] _ in self?.refreshHistory() }
        scratchpadPreferenceObserver = NotificationCenter.default.publisher(for: SettingsStore.scratchpadPreferenceDidChange, object: store)
            .sink { [weak self] note in
                guard let enabled = note.userInfo?["enabled"] as? Bool else { return }
                self?.adoptScratchpadPreference(enabled)
            }
        templateObserver = NotificationCenter.default.publisher(for: SettingsStore.configurationDidChange, object: store)
            .sink { [weak self] _ in self?.refreshTemplates() }
        refreshHistory()
    }

    func adoptSavedSettings(_ saved: Settings) {
        guard !hasPendingSettingsSave else { return }
        loading = true
        settings = saved; settingsBase = saved
        loadVocabularyRows(from: saved)
        loadError = nil
        loading = false
    }

    var modelInstalled: Bool { FileManager.default.fileExists(atPath: modelPath) }

    var modelPath: String {
        settings.whisperModelPath ?? WhisperTranscriber.defaultModelPath()
    }

    func isSelected(_ model: ModelCatalog.Model) -> Bool {
        ModelCatalog.path(for: model) == modelPath
    }

    /// Point Parla at an already-downloaded model. The debounced save fires
    /// AppDelegate's onSaved, which reloads the context when the path changed.
    func selectModel(_ model: ModelCatalog.Model) {
        modelSelectionEpoch = UUID()
        settings.whisperModelPath = ModelCatalog.path(for: model)
    }

    /// Re-read everything from disk — called when the window opens/becomes key
    /// so external edits (settings file, new dictations) show up.
    func refresh() {
        refreshOriginalCopy()
        // Becoming key must not clobber a pending edit: flush any debounced
        // save before re-reading from disk, or the reload below discards it.
        flushPendingSave()
        loading = true
        defer { loading = false }
        importPreview = nil
        credentialMessage = store.migrateSelectedCredentials()
        settings = store.load()
        if !settings.energyActivityShadowEnabled { onActivityShadowRevoked() }
        settingsBase = settings
        surroundingPolicy = store.currentSurroundingTextPolicy(); surroundingReview = nil
        failoverBackups = settings.cleanupFailover?.backups ?? []; failoverReview = nil
        if store.lastError == nil { onPreparationSaved(settings) }
        else { onPreparationSaveFailed() }
        credentialDraft = ""; cloudKeyDraft = ""; cloudKeyMessage = nil
        refreshCredentialStatus()
        if settings.recognitionEngine == .cloud { refreshCloudKeyStatus() }
        loadError = store.lastError
        onCanceledCaptureConfigurationChanged(loadError == nil)
        // Valid disk state replaces the failed edit; there is no pending save to retry.
        if loadError == nil { saveError = nil }
        reloadParakeetConfiguration()
        recordings.configure(settings: settings, error: loadError, now: recoveryClock())
        refreshRecoveryProjection()
        loadVocabularyRows(from: settings)
        if loadError == nil { history.reload(countLimit: settings.historyTextCount) }
        refreshHistory()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        refreshPermissions()
    }

    /// Write a debounced edit now, so whatever the caller does to
    /// settings.json next lands after it instead of underneath it.
    func flushPendingSave() {
        guard saveItem != nil else { return }
        saveItem?.cancel()
        saveItem = nil
        save()
    }

    /// A finished download switched models behind the Hub's back. Only the
    /// path is taken, not a full refresh(): that rebuilds the dictionary and
    /// snippet rows, which drops focus from a field being typed in.
    func adoptModelPath(_ path: String) {
        loading = true
        defer { loading = false }
        settings.whisperModelPath = path
        settingsBase.whisperModelPath = path
    }

    /// Adopt only the passive authoritative field; preserve drafts and privacy bases.
    func adoptScratchpadPreference(_ enabled: Bool) {
        let wasLoading = loading; loading = true
        settings.scratchpadDictionaryAlternativesEnabled = enabled
        settingsBase.scratchpadDictionaryAlternativesEnabled = enabled
        loading = wasLoading
    }

    func refreshPermissions() {
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        axGranted = AXIsProcessTrusted()
        screenGranted = screenVocabulary.port.hasPermission()
    }
    lazy var screenVocabulary = ScreenVocabulary(port: .live)
    func setScreenVocabulary(_ enabled: Bool) {
        var changed = settings
        screenVocabulary.setEnabled(enabled, in: &changed)
        settings = changed
        refreshPermissions()
    }

    /// Called by the Hub pages' permission tick and onAppear (main), never from refresh(),
    /// which tests reach off the main thread.
    // ponytail: macOS has no permission-change signal; System Settings grants reach Witty only at this Hub tick or the next showIdle().
    @MainActor func refreshWitty() {
        WittyLink.shared.readinessChanged()
        wittyCard = WittyPresence.current() // ponytail: rides the same 2 s tick; WittyLink has no change signal
    }

    /// The system prompt only ever appears once, so anything past `notDetermined`
    /// has to fall through to System Settings or the button does nothing.
    // Permission evidence/request are separate bottoms; a delayed grant changes only evidence.
    var microphoneAuthorization: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }
    var microphoneRequest: (@escaping (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) }
    lazy var microphonePrivacy: () -> Void = { [weak self] in self?.openPrivacyPane("Privacy_Microphone") }
    func requestMicrophone() {
        templates.cancel("Form canceled. Start again after allowing the microphone.")
        guard microphoneAuthorization() == .notDetermined else {
            microphonePrivacy()
            return
        }
        microphoneRequest { [weak self] ok in
            DispatchQueue.main.async { self?.micGranted = ok; MainActor.assumeIsolated { WittyLink.shared.readinessChanged() } }
        }
    }

    func toggleLaunchAtLogin() {
        // Same logic as the menu toggle; fails harmlessly outside a bundled app.
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch { NSLog("%@", "Parla: launch-at-login toggle failed: \(error)") }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Take a recorded chord only if the whole set stays usable. Refusing here
    /// is the guard against binding Parla into a corner — a push-to-talk that
    /// can't be held, a chord the tap can never see, two bindings on one key.
    func setHotkey(_ path: WritableKeyPath<HotkeyBindings, KeyChord>, to chord: KeyChord) {
        var next = settings.hotkeys
        next[keyPath: path] = chord
        if next.problem() != nil {
            hotkeyRefusal = (next, chord)
            refreshHotkeyError()
            return
        }
        hotkeyError = nil
        settings.hotkeys = next
    }

    func setOptionalHotkey(_ path: WritableKeyPath<HotkeyBindings, KeyChord?>, to chord: KeyChord?) {
        guard loadError == nil else { return }
        var next = settings.hotkeys
        next[keyPath: path] = chord
        if next.problem() != nil {
            hotkeyRefusal = (next, chord)
            refreshHotkeyError()
            return
        }
        hotkeyError = nil
        settings.hotkeys = next
    }

    /// Adds the template, or replaces the saved one with its id. Returns what to tell the person, nil once saved.
    func saveNoteTemplate(_ template: NoteKind) -> String? {
        do {
            var next = settings.noteTemplates
            let template = try template.validatedTemplate(others: next)
            if let index = next.firstIndex(where: { $0.id == template.id }) { next[index] = template } else { next.append(template) }
            return writeNoteTemplates(next)
        } catch { return error.localizedDescription }
    }
    func deleteNoteTemplate(_ id: String) -> String? { writeNoteTemplates(settings.noteTemplates.filter { $0.id != id }) }

    /// On disk at once, so a template picked straight away is the new version. A failed write brings the old ones back.
    private func writeNoteTemplates(_ next: [NoteKind]) -> String? {
        let old = settings.noteTemplates
        if loadError == nil { settings.noteTemplates = next; flushPendingSave() }
        guard loadError != nil || saveError != nil else { return nil }
        let wasLoading = loading; loading = true; settings.noteTemplates = old; loading = wasLoading
        return "Couldn't save this change, so your templates are as they were. Check Parla's settings file, then try again."
    }

    @discardableResult
    func savePreset(_ preset: TransformPreset, replacing id: UUID? = nil) -> Bool {
        guard loadError == nil else { return false }
        if let error = preset.validationError { presetError = error; return false }
        var next = settings.transformPresets
        if let id {
            guard let index = next.firstIndex(where: { $0.id == id }), id == preset.id else {
                presetError = "Preset changed. Reopen the editor."; return false
            }
            next[index] = preset
        } else {
            guard !next.contains(where: { $0.id == preset.id }) else { presetError = "This preset already exists."; return false }
            next.append(preset)
        }
        guard Set(next.map(\.id)).count == next.count else { presetError = "This preset already exists."; return false }
        let name = { (p: TransformPreset) in p.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let renamed = settings.transformPresets.first { $0.id == preset.id }.map(name) != name(preset)
        guard !renamed || !next.contains(where: { $0.id != preset.id && name($0) == name(preset) }) else {
            presetError = "Another preset has this name."; return false
        }
        presetError = nil
        settings.transformPresets = next
        return true
    }

    func selectPreset(_ id: UUID?) {
        guard loadError == nil else { return }
        if let id {
            var candidate = settings; candidate.selectedPresetID = id
            do { _ = try candidate.selectedTransformPreset() }
            catch { presetError = String(describing: error); return }
        }
        presetError = nil
        settings.selectedPresetID = id
    }

    func deletePreset(_ id: UUID) {
        guard loadError == nil else { return }
        var next = settings
        next.transformPresets.removeAll { $0.id == id }
        // The chosen preset moves to one that exists, or output returns to cleanup,
        // so no dictation is refused for pointing at a deleted preset.
        if next.selectedPresetID == id {
            next.selectedPresetID = next.transformPresets.first { $0.validationError == nil }?.id
            if next.selectedPresetID == nil, next.outputMode == .selectedPreset { next.outputMode = .cleanup }
        }
        settings = next
        presetError = nil
    }

    var selectedPresetError: String? {
        do { _ = try settings.selectedTransformPreset(); return nil }
        catch { return String(describing: error) }
    }

    func refreshHistory() {
        historyEntries = history.entries
        pendingHistory = history.pendingEntries
        historyError = history.lastError
        for (id, var preview) in historyRetries where !preview.saved {
            if !history.matches(preview.original, version: preview.version) {
                preview.stale = true
                historyRetries[id] = preview
            }
        }
    }

    func reloadHistory() {
        let current = store.load()
        history.reload(countLimit: store.lastError == nil ? current.historyTextCount : nil)
    }
    func clearHistory() { HistoryClearAction.run(invalidateResult: onHistoryCleared, clearHistory: { history.clear() }) }
    func deleteHistory(_ id: UUID) { history.delete(id) }
    func retryHistorySave(_ id: UUID) { history.retrySave(id) }
    func discardHistory(_ id: UUID) { history.discard(id) }
    func retryHistoryTrim() {
        let current = store.load()
        if let count = store.lastError == nil ? current.historyTextCount : history.countLimit {
            history.applyCountLimit(count)
        }
    }
    func copyOriginal(_ entry: HistoryEntry) { copy(entry.raw) }
    func copyResult(_ entry: HistoryEntry) { copy(entry.best) }

    func filteredHistory(_ query: String) -> [HistoryEntry] {
        historyEntries.filter { query.isEmpty || $0.raw.localizedCaseInsensitiveContains(query)
            || ($0.cleaned?.localizedCaseInsensitiveContains(query) ?? false)
            || ($0.appName?.localizedCaseInsensitiveContains(query) ?? false) }
    }

    /// The ONLY pasteboard write in the app — an explicit, user-initiated Copy.
    /// Parla itself never touches the clipboard anywhere else.
    func copy(_ text: String) {
        if let clipboard { clipboard(text); return }
        Self.writeExplicitCopy(text)
    }

    static func writeExplicitCopy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openPrivacyPane(_ pane: String) {
        guard let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    func recordProfileWinners(_ session: DictationSession.Session) {
        lastRecognitionProfile = session.recognitionProfileName
        lastOutputProfile = session.output?.name ?? "Global settings"
    }

    /// Tester input: a bare host ("docs.google.com", as the field suggests) reads as
    /// https, and a web address with no app is tested as if open in Safari.
    func profilePreview(bundleID: String, browserURL: String) -> ProfileResolution {
        let typed = browserURL.trimmingCharacters(in: .whitespaces)
        let url = typed.isEmpty || typed.contains("://") ? typed : "https://" + typed
        let app = bundleID.isEmpty && !url.isEmpty ? "com.apple.Safari" : bundleID
        return ProfileResolver.resolve(settings, at: ProfileDestination(bundleID: app, browserURL: url))
    }

    @discardableResult
    func saveProfile(_ profile: DictationProfile, replacing index: Int? = nil) -> Bool {
        guard loadError == nil else { return false }
        if let error = profile.validationError { profileError = error; return false }
        if profile.enabled, (profile.recognitionEngine ?? settings.recognitionEngine) == .whisper, let path = profile.whisperModelPath {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue else {
                profileError = "Model file not found. Choose another or use the global model."
                return false
            }
        }
        var next = settings.profiles
        if let index {
            guard next.indices.contains(index), next[index].id == profile.id else { profileError = "Profile changed. Reopen the editor."; return false }
            next[index] = profile
        } else { next.append(profile) }
        let warnings = ProfileResolver.warnings(next)
        guard warnings.isEmpty else { profileError = warnings.joined(separator: "\n"); return false }
        profileError = nil
        settings.profiles = next
        return true
    }

    func deleteProfile(at index: Int) {
        guard loadError == nil, settings.profiles.indices.contains(index) else { return }
        settings.profiles.remove(at: index)
        profileError = nil
    }

    func moveProfile(at index: Int, by offset: Int) {
        guard loadError == nil, settings.profiles.indices.contains(index),
              settings.profiles.indices.contains(index + offset) else { return }
        settings.profiles.swapAt(index, index + offset)
    }

    var dictionaryWordKeys: Set<String> {
        Set(words.map { $0.text.trimmingCharacters(in: .whitespaces).lowercased() })
    }

    /// The HUD and the Dictionary page can offer the same correction. Only the first answer counts.
    func resolveDictionaryProposal(_ proposal: DictionaryLearner.Proposal, dismissed: Bool,
                                   in proposals: DictionaryLearner.Store = .shared) {
        guard proposals.pending.contains(proposal) else { return }
        if !dismissed {
            // The HUD can be used before the Hub has ever loaded its editable settings.
            let saved = store.load()
            guard store.lastError == nil else { return }
            if saved != settingsBase { adoptSavedSettings(saved) }
            guard loadError == nil else { return }
            if !dictionaryWordKeys.contains(proposal.to.lowercased()) {
                words.append(.init(text: proposal.to))
            }
            flushPendingSave()
            guard saveError == nil, loadError == nil else { return }
        }
        proposals.resolve(proposal, dismissed: dismissed)
        dictionaryProposals = proposals.pending
        onDictionaryProposalResolved(proposal)
    }

    func moveWord(_ id: UUID, by offset: Int) {
        guard let index = words.firstIndex(where: { $0.id == id }),
              words.indices.contains(index + offset) else { return }
        words.swapAt(index, index + offset)
    }

    func addDictionaryWords(_ text: String) -> (remaining: String, message: String) {
        guard loadError == nil else { return (text, "Fix the settings error before adding words.") }
        var valid: [String] = [], refused: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let word = VocabularyHints.normalized(String(line))
            guard !word.isEmpty else { continue }
            if VocabularyDocument.wordFits(word) { valid.append(word) }
            else { refused.append(word) }
        }
        let additions = VocabularyImportPreview.newWords(valid, excluding: vocabularyDraft.dictionary)
        let skipped = valid.count - additions.count
        if !additions.isEmpty {
            let previous = words
            words += additions.map { WordRow(text: $0) }
            flushPendingSave()
            if loadError != nil || saveError != nil {
                loading = true
                words = previous
                loading = false
                return (text, "Couldn’t save your words. Try again.")
            }
        }
        var message = "Added \(additions.count)."
        if skipped > 0 { message += " Skipped \(skipped) already in your Dictionary." }
        if !refused.isEmpty {
            message += " \(refused.count) \(refused.count == 1 ? "line" : "lines") couldn't be added."
        }
        return (refused.joined(separator: "\n"), message)
    }

    func previewVocabulary(_ data: Data) {
        flushPendingSave()
        importPreview = nil
        guard loadError == nil, saveError == nil else {
            transferMessage = "Fix the settings error before importing."
            return
        }
        let current = store.load()
        loadError = store.lastError
        onCanceledCaptureConfigurationChanged(loadError == nil)
        guard loadError == nil else { return }
        do {
            importPreview = try VocabularyImportPreview(data: data, settings: current)
            transferMessage = nil
        } catch { transferMessage = error.localizedDescription }
    }

    func applyVocabulary(_ mode: VocabularyImportMode) {
        guard loadError == nil, saveError == nil, let preview = importPreview else {
            transferMessage = "Import expired. Choose the file again."
            return
        }
        do {
            let backup = try store.importVocabulary(preview, mode: mode)
            refresh()
            transferMessage = backup.map { "Imported. Backup saved to \($0.path)" } ?? "Added. Your existing entries were kept."
            onSaved()
        } catch {
            transferMessage = error.localizedDescription
            loadError = store.lastError
        onCanceledCaptureConfigurationChanged(loadError == nil)
        }
    }

    func chooseVocabularyImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { previewVocabulary(try VocabularyDocument.readImportData(from: url)) }
        catch { transferMessage = "Couldn't open the file: \(error.localizedDescription)" }
    }

    struct VocabularyDraft {
        /// What each row contributes to the save, in row order, keyed by row id.
        var words: [(id: UUID, value: String)] = []
        var snippetRows: [(id: UUID, value: LiteralReplacement)] = []
        var replacementRows: [(id: UUID, value: LiteralReplacement)] = []
        /// Why a row's draft is not saved, keyed by row id. Shown next to the row.
        var problems: [UUID: String] = [:]
        var dictionary: [String] { words.map(\.value) }
        var snippets: [String: String] {
            Dictionary(snippetRows.map { ($0.value.source, $0.value.replacement) }, uniquingKeysWith: { old, _ in old })
        }
        var replacements: [LiteralReplacement] { replacementRows.map(\.value) }
    }

    /// What save() writes for words, snippets and replacements, checked with the
    /// rules dictation, recognition and export use. An unedited saved row is kept
    /// as is, even if a newer rule would refuse it. A new or edited row that would
    /// not work is refused with a reason; an edited one keeps its saved value.
    // ponytail: recomputed per render; memoize if long lists make typing lag.
    var vocabularyDraft: VocabularyDraft {
        var draft = VocabularyDraft()
        // An unchanged field keeps its exact saved text, so outer spaces don't make it look edited.
        draft.words = Self.vet(words.map { ($0.id, $0.text == $0.saved ? $0.text : VocabularyHints.normalized($0.text), $0.saved) }
                                   .filter { !$0.1.isEmpty || $0.2 != nil },
                               key: VocabularyHints.key, duplicate: "Already in your dictionary.", problems: &draft.problems) { word, _ in
            word.isEmpty ? "Type a word, or delete it." : VocabularyDocument.wordFits(word) ? nil : "This word is too long."
        }
        // A snippet is a trigger/expansion pair; LiteralReplacement is that pair.
        draft.snippetRows = Self.vet(
            snippets.map { ($0.id, LiteralReplacement(source: $0.trigger == $0.saved?.source ? $0.trigger : $0.trigger.trimmingCharacters(in: .whitespaces),
                                                      replacement: $0.expansion), $0.saved) }
                .filter { !$0.1.source.isEmpty || $0.2 != nil },
            key: { Eval.normalizeForWER($0.source) }, // Pipeline.snippetExpansion's key
            sameKey: { $0.source == $1.source },
            duplicate: "Parla hears this the same as another phrase.", problems: &draft.problems) { snippet, saved in
                if snippet.source != saved?.source {
                    if snippet.source.isEmpty { return "Type a phrase, or delete the snippet." }
                    if Eval.normalizeForWER(snippet.source).isEmpty { return "Use words or numbers, not only symbols." }
                    if !VocabularyDocument.snippetFits(trigger: snippet.source, expansion: "") { return "This phrase is too long." }
                }
                if snippet.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Add the text to type." }
                return snippet.replacement.utf8.count <= VocabularyDocument.maxTextBytes ? nil : "This text is too long."
            }
        draft.replacementRows = Self.vet(
            replacements.map { ($0.id, LiteralReplacement(source: $0.source, replacement: $0.replacement), $0.saved) }
                .filter { !$0.1.source.isEmpty || $0.2 != nil },
            key: \.source, sameKey: { $0.source == $1.source },
            duplicate: "This already has a replacement.", problems: &draft.problems) { rule, saved in
                if rule.source.isEmpty { return "Type a word or phrase, or delete the replacement." }
                let fits = (rule.source == saved?.source || rule.source.utf8.count <= VocabularyHints.maxHintBytes)
                    && rule.replacement.utf8.count <= VocabularyDocument.maxTextBytes
                return fits ? nil : "This replacement is too long."
            }
        return draft
    }

    /// Each row's contribution to the save. A row equal to its saved value keeps it.
    /// Any other row must pass `problem` and, unless `sameKey` says its key field is
    /// unchanged from its saved value, must not share a key with another kept row.
    /// A refused edit keeps its saved value; only deleting a row removes it. A blank
    /// new row is skipped and a refused new one is left out.
    private static func vet<V: Hashable, K: Hashable>(
        _ rows: [(UUID, V, V?)], key: (V) -> K, sameKey: (V, V) -> Bool = { _, _ in false }, duplicate: String,
        problems: inout [UUID: String], problem: (V, V?) -> String?) -> [(id: UUID, value: V)] {
        var keep: [UUID: V] = [:], fixed = Set<UUID>()
        for (id, value, saved) in rows {
            if let saved, value == saved { keep[id] = saved; continue }
            if let reason = problem(value, saved) {
                problems[id] = reason
                if let saved { keep[id] = saved }
            } else if let saved, sameKey(value, saved) { fixed.insert(id) }
        }
        // A refused edit falls back to its saved value, which can collide with a row
        // accepted before it; repeat until no fallback is added.
        // ponytail: O(n²) in the worst case; fine for hand-edited lists.
        var added = true
        while added {
            added = false
            var keys = Set(rows.compactMap { keep[$0.0].map(key) ?? (fixed.contains($0.0) ? key($0.1) : nil) })
            for (id, value, saved) in rows where keep[id] == nil && !fixed.contains(id) && problems[id] == nil {
                if keys.insert(key(value)).inserted { continue }
                problems[id] = duplicate
                if let saved { keep[id] = saved; added = true }
            }
        }
        return rows.compactMap { id, value, _ in keep[id].map { (id, $0) } ?? (problems[id] == nil ? (id, value) : nil) }
    }

    /// Rows for `saved`, keeping each refused draft in place of the row for its saved
    /// value (or at the end if that value is gone), so a refresh keeps what was typed.
    private func loadVocabularyRows(from saved: Settings) {
        let refused = vocabularyDraft.problems
        func keeping<R: VocabularyRow>(_ fresh: [R], _ old: [R]) -> [R] {
            var rows = fresh
            for var row in old where refused[row.id] != nil {
                if let i = rows.firstIndex(where: { refused[$0.id] == nil && $0.saved != nil && $0.saved == row.saved }) { rows[i] = row }
                else { row.saved = nil; rows.append(row) }
            }
            return rows
        }
        words = keeping(saved.dictionary.map { WordRow(text: $0, saved: $0) }, words)
        snippets = keeping(saved.snippets.sorted { $0.key < $1.key }.map {
            SnippetRow(trigger: $0.key, expansion: $0.value, saved: LiteralReplacement(source: $0.key, replacement: $0.value)) }, snippets)
        replacements = keeping(saved.replacements.map { ReplacementRow(source: $0.source, replacement: $0.replacement, saved: $0) }, replacements)
    }

    /// After a save, each row remembers the value it was saved as.
    private func rememberSaved(_ draft: VocabularyDraft) {
        let w = Dictionary(uniqueKeysWithValues: draft.words), s = Dictionary(uniqueKeysWithValues: draft.snippetRows)
        let r = Dictionary(uniqueKeysWithValues: draft.replacementRows)
        words = words.map { var row = $0; row.saved = w[row.id]; return row }
        snippets = snippets.map { var row = $0; row.saved = s[row.id]; return row }
        replacements = replacements.map { var row = $0; row.saved = r[row.id]; return row }
    }

    func exportVocabulary() {
        flushPendingSave()
        guard loadError == nil, saveError == nil else {
            transferMessage = "Fix the settings error before exporting."
            return
        }
        let current = store.load()
        loadError = store.lastError
        onCanceledCaptureConfigurationChanged(loadError == nil)
        guard loadError == nil else { return }
        do {
            let data = try VocabularyDocument(settings: current).encoded()
            guard let url = vocabularyExportPanel() else { return }
            try withValidatedExportDestination(url,fileExtension:"json") { try vocabularyExportWriter(data,url) }
            transferMessage = "Exported."
        } catch let error as VocabularyTransferError {
            transferMessage = "Couldn’t export. " + (error.errorDescription ?? "")
        } catch { transferMessage = "Couldn’t export. Choose another location and try again." }
    }

    /// Debounced whole-file save — same style as the menu's Set API Key path.
    private func touch(invalidateParakeet: Bool = true) {
        guard !loading, loadError == nil else { return }
        if invalidateParakeet { onParakeetDraftChanged() }
        importPreview = nil
        saveItem?.cancel()
        // Cleared as it fires: a non-nil saveItem has to mean "an edit is still
        // unsaved". Left set, the next flush replayed this save over anything
        // written to settings.json since.
        let item = DispatchWorkItem { [weak self] in
            self?.saveItem = nil
            self?.save()
        }
        saveItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    private func save() {
        // A save scheduled while the file was valid must never fire after the
        // file has since been found invalid — never overwrite a file the user
        // is hand-fixing.
        guard loadError == nil else { return }
        let current = store.load()
        guard store.lastError == nil else {
            loadError = store.lastError
        onCanceledCaptureConfigurationChanged(loadError == nil)
            saveError = "Couldn’t save settings because settings.json can’t be read. Fix it, then try again."
            clearLastOriginal()
            onCanceledCaptureConfigurationChanged(false)
            recordings.configure(settings: current, error: store.lastError, now: recoveryClock())
            refreshRecoveryProjection()
            return
        }
        var s = settings
        // Refused rows are left out, so they never block unrelated settings.
        let draft = vocabularyDraft
        s.dictionary = draft.dictionary; s.snippets = draft.snippets; s.replacements = draft.replacements
        var oldWithoutShadow = current; oldWithoutShadow.energyActivityShadowEnabled = false
        var newWithoutShadow = s; newWithoutShadow.energyActivityShadowEnabled = false
        let shadowOnlySave = activityShadowDraftTouched && oldWithoutShadow == newWithoutShadow
        do {
            try onPreparationBeforeSave(s)
            if s.nativePreparationSafeStartEnabled, let generation = requestedPreparationConsent, preparedConsent != generation {
                try onPreparationConsent(generation)
                preparedConsent = generation
            }
            // The full writer preserves the fresh flag under its own lock;
            // spelling-action input limits do not restrict ordinary Hub edits.
            s = try store.savePreservingTemplates(s, replacing: settingsBase)
            templateDocument = s.guidedTemplates
            loading = true
            settings = s
            settingsBase = s
            rememberSaved(draft)
            loading = false
            saveError = nil
            requestedPreparationConsent = nil; preparedConsent = nil
            activityShadowDraftTouched = false
            if !shadowOnlySave { reloadParakeetConfiguration(); onPreparationSaved(s) }
            history.applyCountLimit(s.historyTextCount)
            recordings.configure(settings: s, error: nil, now: recoveryClock())
            refreshRecoveryProjection()
            // Compare net saved values: these passive choices (including a
            // coalesced revert) must not enter mic/model/credential setup.
            refreshOriginalCopy()
            onCanceledCaptureConfigurationChanged(true)
            var oldGeneral = current; oldGeneral.mouseBinding = nil
            var newGeneral = s; newGeneral.mouseBinding = nil
            oldGeneral.energyActivityShadowEnabled = false; newGeneral.energyActivityShadowEnabled = false
            oldGeneral.recognitionPreviewModelID = nil; newGeneral.recognitionPreviewModelID = nil
            oldGeneral.streamPreviewEnabled = false; newGeneral.streamPreviewEnabled = false
            oldGeneral.canceledCaptureUndoEnabled = false
            newGeneral.canceledCaptureUndoEnabled = false
            oldGeneral.clipboardReceiptRestoreEnabled = false
            newGeneral.clipboardReceiptRestoreEnabled = false
            oldGeneral.keepLastOriginalEnabled = false
            newGeneral.keepLastOriginalEnabled = false
            oldGeneral.nativePreparationSafeStartEnabled = false; newGeneral.nativePreparationSafeStartEnabled = false
            oldGeneral.nativePreparationConsent = nil; newGeneral.nativePreparationConsent = nil
            oldGeneral.scratchpadDictionaryAlternativesEnabled = false
            newGeneral.scratchpadDictionaryAlternativesEnabled = false
            oldGeneral.screenVocabularyEnabled = false; newGeneral.screenVocabularyEnabled = false
            // A setup-only provider choice must not start loading a model still downloading.
            // Other changes in the same save (including a new engine) still reach onSaved.
            if !current.onboardingCompleted, s.usesAppleIntelligence {
                oldGeneral.cleanup.provider = newGeneral.cleanup.provider
            }
            if oldGeneral == newGeneral {
                onMouseBindingSaved()
            } else { onSaved() }
        } catch {
            onPreparationSaveFailed()
            if (error as? PreparationRefusal) == .busy { onPreparationSaveDeferred() }
            onCanceledCaptureConfigurationChanged(false)
            saveError = (error as? PreparationRefusal)?.description ?? "Couldn't save settings: \(error.localizedDescription)"
        }
    }
}

/// App-owned lazy Hub references only. Input-source observation belongs to the
/// one ShortcutLabels, and tap updates never evaluate an AppDelegate lazy getter.
final class HubBootstrapState {
    let shortcutLabels: ShortcutLabels
    private(set) var existingHub: HubModel?
    private(set) var tapStatus = InputTapStatus.unavailable
    init(shortcutLabels: ShortcutLabels = ShortcutLabels()) { self.shortcutLabels = shortcutLabels }
    func resolve(_ create: () -> HubModel) -> HubModel {
        if let existingHub { return existingHub }
        let hub = create(); attach(hub); return hub
    }
    func attach(_ hub: HubModel) {
        precondition(hub.shortcutLabels === shortcutLabels)
        existingHub = hub; hub.inputTapStatus = tapStatus
    }
    func updateTapStatus(_ value: InputTapStatus) {
        tapStatus = value; existingHub?.inputTapStatus = value
    }
}
