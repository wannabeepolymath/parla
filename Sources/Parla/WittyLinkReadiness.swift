import Foundation
import ParlaCore

/// Whether Parla can dictate right now, and the first reason it can't. Sent to Witty in `hello`.
struct WittyLinkReadiness: Equatable {
    let ready: Bool
    let reason: String?

    static let isReady = WittyLinkReadiness(ready: true, reason: nil)

    /// First failing check wins: Safe Start, model, permissions, meeting.
    static func evaluate(modelInstalled: Bool, micAllowed: Bool, accessibilityAllowed: Bool,
                         safeStart: Bool, meetingActive: Bool) -> WittyLinkReadiness {
        if safeStart { return .init(ready: false, reason: "safeStart") }
        if !modelInstalled { return .init(ready: false, reason: "model") }
        if !micAllowed || !accessibilityAllowed { return .init(ready: false, reason: "permissions") }
        if meetingActive { return .init(ready: false, reason: "meeting") }
        return .isReady
    }
}

extension AppDelegate {
    /// Live inputs for `WittyLink.readiness`. Whisper counts as installed when the
    /// selected model file exists (it loads on first use); the other engines use
    /// their cached preparation result, as the menu-bar health check does.
    @MainActor var wittyReadiness: WittyLinkReadiness {
        let settings = store.load()
        let request = RecognitionRequest(settings: settings)
        let model: Bool
        switch request.selection.engine {
        case .whisper: model = FileManager.default.fileExists(atPath: request.modelPath)
        case .appleSpeech: model = appleSpeechPreparation.cachedRefusal(for: request) == nil
        case .parakeet: model = parakeetPreparation.cachedRefusal(for: request) == nil
        case .invalid: model = false
        }
        let safeStartBlocks: Set<PreparationStatus> = [.paused, .trackingUnavailable, .unsupportedSelection]
        return .evaluate(modelInstalled: model, micAllowed: micGranted, accessibilityAllowed: axGranted,
                         safeStart: safeStartBlocks.contains(nativePreparation.snapshot.status),
                         meetingActive: meetingHub.model.stoppingAvailable)
    }
}
