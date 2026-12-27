import Foundation

/// 16 kHz mono 16-bit little-endian PCM WAV for the cloud upload.
enum CloudWAV {
    /// Groq caps attachments at 25 MB; 24,000,000 B ≈ 12.5 min of audio.
    static let maxBytes = 24_000_000
    static func encode(_ samples: [Float]) -> Data {
        var d = Data(capacity: 44 + samples.count * 2)
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let pcm = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); le(36 + pcm); d.append(contentsOf: Array("WAVEfmt ".utf8))
        le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(16_000)); le(UInt32(32_000)); le(UInt16(2)); le(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); le(pcm)
        for s in samples { le(Int16(max(-1, min(1, s)) * 32767)) }
        return d
    }
}

/// Batch-only engine: uploads the finished recording to an OpenAI-compatible
/// `/audio/transcriptions` endpoint and falls back to the local client on any failure except abort.
public final class CloudRecognition: RecognitionClient {
    public enum Fallback: Equatable {
        case unavailable, keyRejected, passwordField
        public var message: String {
            switch self {
            case .unavailable: return "Cloud unavailable — used the local model"
            case .keyRejected: return "Cloud key rejected — used the local model"
            case .passwordField: return "Cloud skipped for secure input — used the local model"
            }
        }
        #if os(macOS) // HUDState lives in DictationSession, which iOS does not compile.
        /// The pill to show after delivery, or nil to leave it: only a plain success is replaced
        /// (errors, cleanup warnings and history feedback stay), and never over a password field.
        public func hudNotice(over shown: HUDState?, secure: Bool) -> HUDState? {
            Self.hudNotice(message, over: shown, secure: secure)
        }
        static func hudNotice(_ message: String, over shown: HUDState?, secure: Bool) -> HUDState? {
            !secure && shown == .done ? .notice(message) : nil
        }
        #endif
    }
    public private(set) var lastFallback: Fallback?
    public let capabilities = RecognitionCapabilities.cloud
    public let promptBudget: PromptBudget? = PromptBudget(capacity: 200, count: { ($0.utf8.count + 2) / 3 })

    let baseURL: String, model: String
    let apiKey: () -> String?
    let http: HTTPPosting
    let mayUpload: () async -> Bool
    let local: () async throws -> RecognitionClient

    public init(baseURL: String, model: String, apiKey: @escaping () -> String?, http: HTTPPosting = URLSessionPoster(),
                mayUpload: @escaping () async -> Bool = { true },
                local: @escaping () async throws -> RecognitionClient) {
        self.baseURL = baseURL; self.model = model; self.apiKey = apiKey; self.http = http; self.local = local
        self.mayUpload = mayUpload
    }

    private enum Upload: Error { case canceled, failed(Fallback) }

    public func recognize(_ samples: [Float], initialPrompt: String?, language: String?, shouldAbort: (() -> Bool)?) async -> RecognitionNativeOutcome {
        lastFallback = nil
        do {
            return .completed(.init(text: try await upload(samples, prompt: initialPrompt, language: language, shouldAbort: shouldAbort)))
        } catch Upload.canceled {
            return .canceled
        } catch Upload.failed(let fallback) {
            lastFallback = fallback
        } catch {
            lastFallback = .unavailable
        }
        if aborted(shouldAbort) { lastFallback = nil; return .canceled }
        // The local client is built only here, on fallback.
        let client = try? await local()
        if aborted(shouldAbort) { lastFallback = nil; return .canceled } // building the local model can take a while
        guard let client else { return .failed(.clientUnavailable) }
        return await client.recognize(samples, initialPrompt: initialPrompt, language: language, shouldAbort: shouldAbort)
    }

    public func transcribe(_ samples: [Float], initialPrompt: String?, language: String?, shouldAbort: (() -> Bool)?) async -> String? {
        await recognize(samples, initialPrompt: initialPrompt, language: language, shouldAbort: shouldAbort).text
    }

    /// The user's cancel and Swift Task cancellation both mean: no upload, no fallback.
    private func aborted(_ shouldAbort: (() -> Bool)?) -> Bool { shouldAbort?() == true || Task.isCancelled }

    /// Loopback, `.local`, or a private IPv4 range (10/8, 172.16/12, 192.168/16).
    /// ponytail: literal host check only; no DNS, so a public name resolving to a private IP still needs a key.
    static func isLocalHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        if h == "localhost" || h == "::1" || h.hasSuffix(".local") { return true }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (127, _), (10, _), (192, 168), (172, 16...31): return true
        default: return false
        }
    }

    private func upload(_ samples: [Float], prompt: String?, language: String?, shouldAbort: (() -> Bool)?) async throws -> String {
        if aborted(shouldAbort) { throw Upload.canceled }
        guard 44 + samples.count * 2 <= CloudWAV.maxBytes else { throw Upload.failed(.unavailable) }
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: base + "/audio/transcriptions") else { throw Upload.failed(.unavailable) }
        let key = apiKey()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A server on this Mac or the local network may need no key; anything else does.
        guard !key.isEmpty || Self.isLocalHost(url.host) else { throw Upload.failed(.keyRejected) }

        let boundary = "parla-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model); field("response_format", "json"); field("temperature", "0")
        if let language { field("language", language) }
        if let prompt, !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(CloudWAV.encode(samples))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        req.httpBody = body

        if aborted(shouldAbort) { throw Upload.canceled }
        let allowed = await mayUpload() // last look at focus: nothing may sit between this and the POST
        if aborted(shouldAbort) { throw Upload.canceled }
        guard allowed else { throw Upload.failed(.passwordField) }
        let result = try? await http.post(req)
        if aborted(shouldAbort) { throw Upload.canceled }
        guard let (data, response) = result, let status = (response as? HTTPURLResponse)?.statusCode else { throw Upload.failed(.unavailable) }
        if status == 401 || status == 403 { throw Upload.failed(.keyRejected) }
        struct Reply: Decodable { let text: String }
        guard status == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw Upload.failed(.unavailable) }
        return reply.text
    }
}
