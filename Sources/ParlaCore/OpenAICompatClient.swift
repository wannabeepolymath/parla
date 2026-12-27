import Foundation

/// Cleanup via any OpenAI-compatible /chat/completions endpoint (OpenAI, Ollama, etc.).
/// `apiKey` is optional so keyless local servers (Ollama) work without an Authorization header.
/// `model` is optional too: when nil, the server's first listed model is used.
public struct OpenAICompatClient: CleanupProviding {
    var diagnostics: DiagnosticOperation?
    let baseURL: String
    let apiKey: String?
    let model: String?
    let usage: CleanupUsageSink
    let http: HTTPPosting
    let executionPolicy: HistoryRetryExecutionPolicy?

    public init(baseURL: String, apiKey: String?, model: String?,
                http: HTTPPosting = URLSessionPoster(), usage: @escaping CleanupUsageSink = recordCleanupUsage, executionPolicy: HistoryRetryExecutionPolicy? = nil) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.usage = usage
        self.http = http; self.executionPolicy = executionPolicy
    }

    // ponytail: re-fetched every call when model is empty; cache it if the
    // extra GET per dictation ever matters.
    private func firstServerModel(base: String) async throws -> String {
        guard let url = URL(string: base + "/models") else {
            throw CleanupError(description: "invalid cleanup base URL: \(baseURL)")
        }
        var req = URLRequest(url: url)
        if let apiKey { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 15
        try Task.checkCancellation()
        let (data, response) = try await diagnosticPost(req, using: http, diagnostics: diagnostics)
        try Task.checkCancellation()
        guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CleanupError.api(statusCode: code, data: data, key: apiKey)
        }
        struct Models: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        let ids = try JSONDecoder().decode(Models.self, from: data).data.map(\.id)
        // ponytail: keyword blocklist — /models carries no capability info, so
        // skip the obvious non-chat families (Groq lists whisper first); probe
        // with a tiny chat request if a provider ever names one innocently.
        let nonChat = ["whisper", "tts", "embed", "guard", "moderation", "rerank", "audio", "orpheus"]
        guard let first = ids.first(where: { id in
            !nonChat.contains { id.lowercased().contains($0) }
        }) else {
            throw CleanupError(description: "no chat-capable model in server list — set one in Hub → AI Cleanup")
        }
        return first
    }

    public func clean(transcript: String, context: CleanupContext) async throws -> String {
        try executionPolicy?.check()
        let system = PromptBuilder.system(context: context), user = PromptBuilder.user(transcript: transcript, context: context)
        if let executionPolicy {
            guard system.utf8.count + user.utf8.count <= 16 * 1024 else { throw SegmentedRetryFailure.request }
            try executionPolicy.reserve(128 * 1024)
        }
        defer { executionPolicy?.release(128 * 1024) }
        try Task.checkCancellation()
        // See CleanupClient: idle timeout on a non-streaming completion, so it
        // bounds total generation time — and, because finish() awaits on the
        // processTask chain, also how long a hung provider can stall the next
        // dictation. Keep in lockstep with CleanupClient's 15s.
        return try await send(system: system, user: user, maxTokens: 4096, timeout: { try executionPolicy?.remaining() ?? 15 })
    }

    /// Any system and user text, with cleanup's request, headers and error mapping. For notes;
    /// dictation never calls this, so its 15-second budget above is untouched.
    public func complete(system: String, user: String, maxTokens: Int, timeout: TimeInterval) async throws -> String {
        try await send(system: system, user: user, maxTokens: maxTokens, timeout: { timeout })
    }

    /// `timeout` is read after model discovery, as the budget it draws on may have shrunk meanwhile.
    private func send(system: String, user: String, maxTokens: Int, timeout: () throws -> TimeInterval) async throws -> String {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let modelID: String
        if let model { modelID = model }
        else {
            guard executionPolicy == nil else { throw SegmentedRetryFailure.configuration }
            modelID = try await firstServerModel(base: base)
        }
        guard let url = URL(string: base + "/chat/completions") else {
            throw CleanupError(description: "invalid cleanup base URL: \(baseURL)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if let apiKey { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = try timeout()
        let body: [String: Any] = [
            "model": modelID,
            // Modern OpenAI cap; max_tokens stays absent for o-series/gpt-5-class.
            "max_completion_tokens": maxTokens,
            // Server-default sampling avoids o-series/gpt-5 temperature rejects; degenerate guard covers loops.
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) // same request, same bytes
        if executionPolicy != nil, (req.httpBody?.count ?? 0) > 128 * 1024 { throw SegmentedRetryFailure.request }

        try Task.checkCancellation()
        diagnostics?.providerRequestModel(modelID)
        let (data, response) = try await diagnosticPost(req, using: http, diagnostics: diagnostics)
        try Task.checkCancellation()
        try executionPolicy?.check()
        if let executionPolicy {
            guard data.count <= 256 * 1024 else { throw SegmentedRetryFailure.response }
            try executionPolicy.reserve(data.count * 2)
        }
        defer { executionPolicy?.release(data.count * 2) }
        guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CleanupError.api(statusCode: code, data: data, key: apiKey)
        }

        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    struct Part: Decodable { let text: String? }

                    let content: String?
                    let refusal: String?

                    enum CodingKeys: String, CodingKey { case content, refusal }

                    init(from decoder: Decoder) throws {
                        let c = try decoder.container(keyedBy: CodingKeys.self)
                        refusal = try c.decodeIfPresent(String.self, forKey: .refusal)
                        if let text = try? c.decodeIfPresent(String.self, forKey: .content) {
                            content = text
                            return
                        }
                        let parts = (try? c.decodeIfPresent([Part].self, forKey: .content)) ?? []
                        let text = parts.compactMap(\.text).joined()
                        content = text.isEmpty ? nil : text
                    }
                }
                let message: Message
                let finish_reason: String?
            }
            struct Usage: Decodable { let prompt_tokens: Int?; let completion_tokens: Int? }
            let model: String?
            let choices: [Choice]
            let usage: Usage?
        }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        // Prefer the response's resolved model; older servers omit it, so use
        // the configured/discovered request model as the compatible fallback.
        diagnostics?.providerModel(decoded.model)
        usage(decoded.model ?? modelID, decoded.usage?.prompt_tokens, decoded.usage?.completion_tokens)
        switch decoded.choices.first?.finish_reason {
        case let reason? where reason == "length" || reason == "content_filter":
            throw CleanupError(description: "cleanup response stopped (finish_reason=\(reason))")
        default:
            break
        }
        if let refusal = decoded.choices.first?.message.refusal, !refusal.isEmpty {
            diagnostics?.update { $0.providerOutcome = .refused }
            throw CleanupError(description: "cleanup response refused: \(refusal)")
        }
        let text = decoded.choices.first?.message.content ?? ""
        guard !text.isEmpty else { throw CleanupError(description: "empty response") }
        return text
    }
}
