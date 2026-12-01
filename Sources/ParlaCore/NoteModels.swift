import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The two ways to write notes. Never an automatic switch between them: a failure is reported.
public enum NoteModels {
    public static let providerMaxTokens = 4_000
    public static let providerTimeout: TimeInterval = 90

    /// Apple Intelligence: a fresh session per window with the system text as instructions. nil when unavailable.
    /// Use with `NoteGenerator.onDeviceWindowBytes`.
    public static func onDevice(availability: @autoclosure () -> LocalCleanupReason? = LocalCleanupNative.availability([])) -> NoteModel? {
        guard availability() == nil else { return nil }
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return nil }
        return { system, user in
            let session = LanguageModelSession(model: SystemLanguageModel.default, tools: [], instructions: system)
            return try await session.respond(to: user, options: GenerationOptions(sampling: .greedy)).content
        }
        #else
        return nil
        #endif
    }

    static let serverDefault = "server default"
    /// The provider's display name and the model name `provider` reports for these settings. No credentials.
    public static func identity(_ settings: Settings) -> (provider: String, model: String) {
        if settings.cleanup.provider == "openai-compatible" {
            let model = settings.cleanup.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ("OpenAI-compatible server", model.isEmpty ? serverDefault : model)
        }
        let trimmed = settings.cleanupModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return ("Anthropic", trimmed.isEmpty ? Settings().cleanupModel : trimmed)
    }

    /// The provider and key the user set for AI Cleanup; errors pass through cleanup's credential redaction.
    /// Use with `NoteGenerator.providerWindowBytes`. `http` is the caller's: on iOS it must not clamp to 15 seconds.
    public static func provider(settings: Settings, env: [String: String] = ProcessInfo.processInfo.environment,
                                credentials: CredentialStore, http: HTTPPosting = URLSessionPoster()) throws -> (model: NoteModel, name: String) {
        // Privacy boundary: transcript text leaves the device only on the route the user chose.
        guard settings.notesRoute == "provider" else { throw CredentialFailure("Notes are set to stay on this device.") }
        guard !settings.usesAppleIntelligence else { throw CredentialFailure("Choose a provider in AI Cleanup first.") }
        let scope = try CredentialScope.selected(settings)
        let access = try resolveCleanupCredential(settings: settings, env: env, credentials: credentials)
        let noUsage: CleanupUsageSink = { _, _, _ in } // note calls are not dictation spend
        let name = identity(settings).model
        if settings.cleanup.provider == "openai-compatible" {
            let client = OpenAICompatClient(baseURL: scope.baseURL, apiKey: access.key, model: name == serverDefault ? nil : name,
                                            http: http, usage: noUsage)
            return ({ system, user in
                try await redactingCredential(access) {
                    try await client.complete(system: system, user: user, maxTokens: providerMaxTokens, timeout: providerTimeout)
                }
            }, name)
        }
        guard let key = access.key else { throw CredentialFailure("No API key is set.") }
        let model = name
        let client = CleanupClient(apiKey: key, model: model, http: http, usage: noUsage)
        return ({ system, user in
            try await redactingCredential(access) {
                try await client.complete(system: system, user: user, maxTokens: providerMaxTokens, timeout: providerTimeout)
            }
        }, model)
    }
}
